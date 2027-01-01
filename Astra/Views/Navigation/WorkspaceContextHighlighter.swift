import AppKit

/// Gives the instructions their finished look, and only touches lines that
/// changed. A key costs its own line and the line the cursor left; a code fence
/// that opens or closes costs the lines below it, which `settleFences` takes in
/// slices so no key waits for them.
@MainActor
final class WorkspaceContextHighlighter {
    /// The code block open above and below a line, kept on the line itself so
    /// AppKit moves it along with the text.
    private final class LineFences: NSObject {
        let above: WorkspaceContextMarkdown.Fence?
        let below: WorkspaceContextMarkdown.Fence?

        init(above: WorkspaceContextMarkdown.Fence?, below: WorkspaceContextMarkdown.Fence?) {
            self.above = above
            self.below = below
        }

        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? LineFences else { return false }
            return above == other.above && below == other.below
        }

        override var hash: Int { (above?.length ?? 0) &* 31 &+ (below?.length ?? 0) }
    }

    private static let separateLineLimit = 4
    private static let fencesKey = NSAttributedString.Key("astra.context.fences")

    private let storage: NSTextStorage
    let style: WorkspaceContextTextStyle

    /// The lines that show their marks: the ones the cursor is on.
    private(set) var activeLines: NSRange?
    /// What was typed, pasted or undone since the last `settle`.
    private var editedRange: NSRange?
    /// Starts of lines that may follow a code fence that is no longer there,
    /// or a new one.
    private var linesAfterChangedFence: Set<Int> = []

    /// How many characters were styled since the page opened. The tests hold
    /// an edit to its own line with it.
    private(set) var styledCharacterCount = 0

    init(storage: NSTextStorage, style: WorkspaceContextTextStyle) {
        self.storage = storage
        self.style = style
    }

    var hasPendingEdit: Bool { editedRange != nil }
    var hasUnsettledFences: Bool { !linesAfterChangedFence.isEmpty }

    // MARK: - Edits

    /// Records an edit of the storage. `range` is the edited text as it is
    /// now, `delta` how much longer the whole text became.
    func noteEdit(in range: NSRange, changeInLength delta: Int) {
        let oldEnd = NSMaxRange(range) - delta
        func moved(_ position: Int) -> Int {
            if position >= oldEnd { return position + delta }
            return min(position, range.location)
        }
        if let active = activeLines {
            let start = moved(active.location)
            activeLines = NSRange(location: start, length: max(0, moved(NSMaxRange(active)) - start))
        }
        linesAfterChangedFence = Set(linesAfterChangedFence.map(moved))
        if let earlier = editedRange {
            let start = moved(earlier.location)
            let kept = NSRange(location: start, length: max(0, moved(NSMaxRange(earlier)) - start))
            editedRange = NSUnionRange(kept, range)
        } else {
            editedRange = range
        }
    }

    // MARK: - Styling

    func styleAll(activeLines active: NSRange?) {
        editedRange = nil
        linesAfterChangedFence = []
        activeLines = active
        storage.beginEditing()
        WorkspaceContextMarkdown.forEachLine(
            of: storage.mutableString, in: NSRange(location: 0, length: storage.length)
        ) { line, content in
            style(line, content: content, comparing: false)
        }
        storage.endEditing()
    }

    /// Styles what the last edit changed, and moves the marks to the lines the
    /// cursor is on now.
    func settle(activeLines active: NSRange?) {
        var changed: [NSRange] = []
        if let edited = editedRange {
            // One character more: a line that now starts right after the edit
            // was the end of another one before.
            let start = min(edited.location, storage.length)
            changed.append(NSRange(location: start, length: min(edited.length + 1, storage.length - start)))
        }
        if active != activeLines {
            changed.append(contentsOf: [activeLines, active].compactMap { $0 })
        }
        editedRange = nil
        activeLines = active

        let lines = self.lines(touching: changed)
        guard !lines.isEmpty else { return }
        if lines.count <= Self.separateLineLimit {
            for line in lines {
                // TextKit keeps the layout of all other lines when a finished
                // layout changes in one line. Two lines in one edit, or an edit
                // of a layout that is still open, cost everything below.
                layOut()
                storage.beginEditing()
                style(line, content: contentRange(of: line))
                storage.endEditing()
            }
        } else {
            storage.beginEditing()
            for line in lines { style(line, content: contentRange(of: line)) }
            storage.endEditing()
        }

        let starts = Set(lines.map(\.location))
        for line in lines where !starts.contains(NSMaxRange(line)) {
            noteFenceMismatch(below: line)
        }
    }

    /// Styles lines below a changed code fence, up to about `limit`
    /// characters. It stops where the text already looks right.
    func settleFences(limit: Int) {
        guard hasUnsettledFences else { return }
        var remaining = limit
        storage.beginEditing()
        while remaining > 0, let start = linesAfterChangedFence.min() {
            linesAfterChangedFence.remove(start)
            guard start < storage.length else { continue }
            let line = storage.mutableString.lineRange(for: NSRange(location: start, length: 0))
            guard fences(of: line)?.above != fence(above: line) else { continue }
            style(line, content: contentRange(of: line))
            remaining -= line.length
            noteFenceMismatch(below: line)
        }
        storage.endEditing()
    }

    private func noteFenceMismatch(below line: NSRange) {
        let next = NSMaxRange(line)
        guard line.length > 0, next < storage.length else { return }
        let below = storage.mutableString.lineRange(for: NSRange(location: next, length: 0))
        if fences(of: below)?.above != fence(above: below) { linesAfterChangedFence.insert(next) }
    }

    /// `comparing` changes only the characters that look different.
    private func style(_ line: NSRange, content: NSRange, comparing: Bool = true) {
        guard line.length > 0 else { return }
        let above = fence(above: line)
        let result = WorkspaceContextMarkdown.read(content, of: storage.mutableString, inside: above)
        var kind = result.kind
        if case .fence(let marks) = kind {
            kind = .fence(marks: NSRange(location: marks.location - line.location, length: marks.length))
        }
        let styled = style.styledLine(
            storage.mutableString.substring(with: line),
            content: NSRange(location: 0, length: content.length),
            kind: kind,
            showsMarks: showsMarks(line)
        )
        if above != nil || result.fence != nil {
            styled.addAttribute(
                Self.fencesKey, value: LineFences(above: above, below: result.fence),
                range: NSRange(location: 0, length: styled.length)
            )
        }
        apply(styled, at: line.location, comparing: comparing)
        styledCharacterCount += line.length
    }

    private func apply(_ styled: NSAttributedString, at location: Int, comparing: Bool) {
        let end = location + styled.length
        var position = location
        while position < end {
            var wantedRun = NSRange(), currentRun = NSRange()
            let wanted = styled.attributes(at: position - location, effectiveRange: &wantedRun)
            let current = storage.attributes(at: position, effectiveRange: &currentRun)
            var next = NSMaxRange(wantedRun) + location
            if comparing { next = min(next, NSMaxRange(currentRun), end) }
            if !comparing || !(wanted as NSDictionary).isEqual(to: current) {
                storage.setAttributes(wanted, range: NSRange(location: position, length: next - position))
            }
            position = next
        }
    }

    private func layOut() {
        guard let layoutManager = storage.layoutManagers.first, let container = layoutManager.textContainers.first else { return }
        layoutManager.ensureLayout(for: container)
    }

    private func showsMarks(_ line: NSRange) -> Bool {
        guard let active = activeLines else { return false }
        return line.location == active.location
            || (line.location < NSMaxRange(active) && NSMaxRange(line) > active.location)
    }

    // MARK: - Lines

    private func fences(of line: NSRange) -> LineFences? {
        guard line.location < storage.length else { return nil }
        return storage.attribute(Self.fencesKey, at: line.location, effectiveRange: nil) as? LineFences
    }

    private func fence(above line: NSRange) -> WorkspaceContextMarkdown.Fence? {
        guard line.location > 0 else { return nil }
        let above = storage.attribute(Self.fencesKey, at: line.location - 1, effectiveRange: nil) as? LineFences
        return above?.below
    }

    private func contentRange(of line: NSRange) -> NSRange {
        var start = 0, contentsEnd = 0
        storage.mutableString.getLineStart(
            &start, end: nil, contentsEnd: &contentsEnd, for: NSRange(location: line.location, length: 0)
        )
        return NSRange(location: start, length: contentsEnd - start)
    }

    /// Every line the ranges touch, once, from top to bottom.
    private func lines(touching ranges: [NSRange]) -> [NSRange] {
        var lines: [Int: NSRange] = [:]
        for range in ranges where range.location <= storage.length {
            let whole = storage.mutableString.lineRange(
                for: NSRange(location: range.location, length: min(range.length, storage.length - range.location))
            )
            WorkspaceContextMarkdown.forEachLine(of: storage.mutableString, in: whole) { line, _ in
                lines[line.location] = line
            }
        }
        return lines.values.sorted { $0.location < $1.location }
    }
}
