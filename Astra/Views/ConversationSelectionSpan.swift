import AppKit

/// Where the texts of a conversation sit, and how much of each a drag covers.
///
/// A drag begins in one text, its anchor, and may end over another. Every text
/// between the two in reading order is covered whole, and the one under the
/// pointer up to the pointer. What is not a text has no placement and is
/// passed over: the grey line that stands for work, a note, a run's footer.
///
/// Pure geometry, so the rule can be tested without a window or a mouse.
enum ConversationSelectionSpan {
    /// A table cell: which table, and where in it.
    struct Cell: Hashable {
        var table: UUID
        var row: Int
        var column: Int
        /// The rendered message the table is in. Two messages with the same
        /// text share their parsed blocks, and so the table's own identity.
        var message: UUID?
    }

    /// One text. `frame` is in a space every placement shares, y growing downward.
    struct Placement: Equatable {
        var frame: CGRect
        var cell: Cell?
    }

    /// How much of a text the drag covers.
    enum Reach: Equatable {
        case none
        case whole
        /// From the text's start to the pointer.
        case upToPointer
        /// From the pointer to the text's end.
        case fromPointer
    }

    /// Where the pointer is relative to a text, in reading order.
    enum Side: Equatable {
        case before
        case inside
        case after
    }

    struct Cover: Equatable {
        /// Indices into the placements, first text first.
        var order: [Int]
        /// By placement index. The anchor's own is `.none`: its text view
        /// keeps its own selection.
        var reaches: [Reach]
        /// Which way the anchor's own selection must run to meet the rest.
        var anchorSide: Side
    }

    /// What a drag from the text at `anchor` to `pointer` covers.
    static func cover(anchor: Int, pointer: CGPoint, placements: [Placement]) -> Cover {
        let bands = bands(of: placements)
        let order = readingOrder(placements, bands: bands)
        var rank = [Int](repeating: 0, count: placements.count)
        for (position, index) in order.enumerated() { rank[index] = position }

        var reaches = [Reach](repeating: .none, count: placements.count)
        var anchorSide = Side.inside
        for index in placements.indices {
            let side = side(of: pointer, placement: placements[index], band: bands[index])
            if index == anchor {
                anchorSide = side
            } else if rank[index] > rank[anchor] {
                // After the anchor: covered once the pointer has reached it.
                reaches[index] = side == .before ? .none : side == .inside ? .upToPointer : .whole
            } else {
                reaches[index] = side == .after ? .none : side == .inside ? .fromPointer : .whole
            }
        }
        return Cover(order: order, reaches: reaches, anchorSide: anchorSide)
    }

    /// What a copy writes between two texts that follow one another: a tab
    /// between the cells of a row and a line break between rows, the form a
    /// spreadsheet pastes into columns; a blank line between anything else.
    static func separator(_ first: Placement, _ second: Placement) -> String {
        if let a = first.cell, let b = second.cell, a.table == b.table, a.message == b.message {
            return a.row == b.row ? "\t" : "\n"
        }
        return "\n\n"
    }

    /// The lines a text shares with its neighbours: for a cell its whole row,
    /// which is as tall as its tallest cell; for any other text its own frame.
    private static func bands(of placements: [Placement]) -> [ClosedRange<CGFloat>] {
        struct Row: Hashable {
            let table: UUID
            let message: UUID?
            let row: Int
        }
        var rows: [Row: ClosedRange<CGFloat>] = [:]
        for placement in placements {
            guard let cell = placement.cell else { continue }
            let key = Row(table: cell.table, message: cell.message, row: cell.row)
            let own = placement.frame.minY...placement.frame.maxY
            rows[key] = rows[key].map { min($0.lowerBound, own.lowerBound)...max($0.upperBound, own.upperBound) } ?? own
        }
        return placements.map { placement in
            placement.cell.flatMap { rows[Row(table: $0.table, message: $0.message, row: $0.row)] }
                ?? placement.frame.minY...placement.frame.maxY
        }
    }

    private static func readingOrder(_ placements: [Placement], bands: [ClosedRange<CGFloat>]) -> [Int] {
        placements.indices.sorted { a, b in
            if bands[a].lowerBound != bands[b].lowerBound { return bands[a].lowerBound < bands[b].lowerBound }
            if let first = placements[a].cell?.column, let second = placements[b].cell?.column, first != second {
                return first < second
            }
            if placements[a].frame.minX != placements[b].frame.minX {
                return placements[a].frame.minX < placements[b].frame.minX
            }
            return a < b
        }
    }

    private static func side(of pointer: CGPoint, placement: Placement, band: ClosedRange<CGFloat>) -> Side {
        if pointer.y < band.lowerBound { return .before }
        if pointer.y >= band.upperBound { return .after }
        // On a text's own lines the pointer is in it, however far to one
        // side: the selection then ends at that line's edge. A cell has
        // neighbours on its lines, so the pointer can be before or past it.
        guard placement.cell != nil else { return .inside }
        if pointer.x < placement.frame.minX { return .before }
        if pointer.x >= placement.frame.maxX { return .after }
        return .inside
    }
}

/// The part of a conversation's selection that lies outside the text the drag
/// began in.
///
/// A text view selects only within itself. This carries a drag on into the
/// texts it passes over: each shows its part highlighted, and a copy joins the
/// parts in reading order. The text the drag began in stays first responder
/// and keeps its own selection, so Copy, the menu and the quote button work as
/// they do for a selection in one text.
@MainActor
final class ConversationSelectionReach {
    private let texts = NSHashTable<MarkdownProseTextView>.weakObjects()
    /// The text the drag began in.
    private(set) weak var anchor: MarkdownProseTextView?
    /// The texts of the selection, first one first, the anchor among them.
    private var parts: [Part] = []

    private struct Part {
        weak var view: MarkdownProseTextView?
        let placement: ConversationSelectionSpan.Placement
    }

    /// The anchor redraws its selection when its window gains or loses key;
    /// the texts the selection runs into are told here.
    private var keyStateWatch: KeyStateWatch?

    private final class KeyStateWatch {
        private var tokens: [NSObjectProtocol] = []

        init(window: NSWindow, onChange: @escaping @MainActor () -> Void) {
            tokens = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification].map { name in
                NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { _ in
                    MainActor.assumeIsolated { onChange() }
                }
            }
        }

        deinit {
            tokens.forEach(NotificationCenter.default.removeObserver)
        }
    }

    private func watchKeyState(of window: NSWindow?) {
        keyStateWatch = window.map { KeyStateWatch(window: $0) { [weak self] in self?.redisplayParts() } }
    }

    private func redisplayParts() {
        for part in parts where part.view !== anchor { part.view?.needsDisplay = true }
    }

    func add(_ view: MarkdownProseTextView) {
        texts.add(view)
    }

    func remove(_ view: MarkdownProseTextView) {
        texts.remove(view)
        if anchor === view {
            clear()
        } else if view.reachRange != nil {
            view.setReach(nil)
            parts.removeAll { $0.view === view || $0.view == nil }
        }
    }

    /// True when the selection that began in `view` runs into other texts.
    func extends(from view: MarkdownProseTextView) -> Bool {
        anchor === view && parts.contains { $0.view != nil && $0.view !== view }
    }

    /// True when a selection that began in another text covers part of `view`.
    func covers(_ view: MarkdownProseTextView) -> Bool {
        anchor != nil && anchor !== view && view.reachRange != nil
    }

    /// Carries the selection that began in `anchor` on to the pointer.
    /// Returns where the pointer is relative to the anchor, and whether what
    /// the other texts show changed.
    @discardableResult
    func extend(
        from anchor: MarkdownProseTextView,
        toWindowPoint pointer: NSPoint,
        granularity: NSSelectionGranularity = .selectByCharacter
    ) -> (anchorSide: ConversationSelectionSpan.Side, changed: Bool) {
        if self.anchor !== anchor {
            clear()
            self.anchor = anchor
            watchKeyState(of: anchor.window)
        }
        guard let window = anchor.window else { return (.inside, false) }
        let views = texts.allObjects.filter { $0.window === window && !$0.isHiddenOrHasHiddenAncestor }
        guard let anchorIndex = views.firstIndex(where: { $0 === anchor }) else { return (.inside, false) }
        // Window space has y growing upward; reading order wants it downward.
        let placements = views.map { view -> ConversationSelectionSpan.Placement in
            let frame = view.convert(view.bounds, to: nil)
            return .init(
                frame: CGRect(x: frame.minX, y: -frame.maxY, width: frame.width, height: frame.height),
                cell: view.selectionCell
            )
        }
        let cover = ConversationSelectionSpan.cover(
            anchor: anchorIndex,
            pointer: CGPoint(x: pointer.x, y: -pointer.y),
            placements: placements
        )

        var changed = false
        var parts: [Part] = []
        var kept = Set<ObjectIdentifier>()
        for index in cover.order {
            let view = views[index]
            if index != anchorIndex {
                if view.setReach(cover.reaches[index], windowPoint: pointer, granularity: granularity) { changed = true }
                guard view.reachRange != nil else { continue }
            }
            parts.append(Part(view: view, placement: placements[index]))
            kept.insert(ObjectIdentifier(view))
        }
        // A text that was part of the selection and has left the window.
        for part in self.parts {
            guard let view = part.view, !kept.contains(ObjectIdentifier(view)) else { continue }
            if view.setReach(nil) { changed = true }
        }
        self.parts = parts
        return (cover.anchorSide, changed)
    }

    /// Lets go of what the selection covered outside its anchor.
    func clear() {
        for part in parts where part.view !== anchor { part.view?.setReach(nil) }
        parts.removeAll(keepingCapacity: true)
        anchor = nil
        watchKeyState(of: nil)
    }

    /// The whole selection as a copy writes it: the anchor's own selected
    /// text, given, with the parts before and after it.
    func text(anchorText: String) -> String {
        let joined = parts.contains { $0.view != nil && $0.view !== anchor }
        guard joined else { return anchorText }
        var output = ""
        var previous: ConversationSelectionSpan.Placement?
        for part in parts {
            guard let view = part.view else { continue }
            var piece = view === anchor ? anchorText : view.reachPlainText
            if part.placement.cell != nil {
                // One line per row, one tab per cell: a cell's own breaks would shift the columns.
                piece = piece.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
            } else if piece.isEmpty {
                continue
            }
            if let previous { output += ConversationSelectionSpan.separator(previous, part.placement) }
            output += piece
            previous = part.placement
        }
        return output
    }
}
