import Foundation

/// What the Context page reads from Markdown, one line at a time, so an edit
/// costs one line and not the whole text. The inline marks come from
/// `MarkdownSourceSyntaxTokenizer`, the same as in the other instruction
/// editors.
enum WorkspaceContextMarkdown {
    typealias Token = MarkdownSourceSyntaxTokenizer.Token

    /// An open code block: only a run of the same character, at least as long,
    /// closes it.
    struct Fence: Equatable {
        let mark: unichar
        let length: Int
    }

    enum LineKind: Equatable {
        case text
        case code
        case table
        /// A line that opens or closes a code block. `marks` are its backticks
        /// or tildes, without the language name.
        case fence(marks: NSRange)
    }

    struct Heading: Equatable {
        let title: String
        let level: Int
        let location: Int
    }

    // MARK: - Lines

    /// Reads a line, given the code block that is open above it, and says
    /// which one is open below it. `line` has no line break.
    static func read(_ line: NSRange, of text: NSString, inside fence: Fence?) -> (kind: LineKind, fence: Fence?) {
        let candidate = fenceCandidate(line, of: text)
        if let fence {
            guard let candidate, !candidate.hasInfo,
                  candidate.fence.mark == fence.mark, candidate.fence.length >= fence.length else {
                return (.code, fence)
            }
            return (.fence(marks: candidate.marks), nil)
        }
        if let candidate {
            return (.fence(marks: candidate.marks), candidate.fence)
        }
        return (startsTableRow(line, of: text) ? .table : .text, nil)
    }

    private static func fenceCandidate(
        _ line: NSRange,
        of text: NSString
    ) -> (fence: Fence, marks: NSRange, hasInfo: Bool)? {
        let end = NSMaxRange(line)
        var start = line.location
        while start < end, text.character(at: start) == Character.space { start += 1 }
        // Four spaces make an indented block, not a fence.
        guard start < end, start - line.location <= 3 else { return nil }
        let mark = text.character(at: start)
        guard mark == Character.backtick || mark == Character.tilde else { return nil }
        var stop = start
        while stop < end, text.character(at: stop) == mark { stop += 1 }
        guard stop - start >= 3 else { return nil }
        let info = text.substring(with: NSRange(location: stop, length: end - stop))
            .trimmingCharacters(in: .whitespaces)
        // "```like this```" on one line is inline code.
        if mark == Character.backtick, info.contains("`") { return nil }
        return (
            Fence(mark: mark, length: stop - start),
            NSRange(location: start, length: stop - start),
            !info.isEmpty
        )
    }

    private static func startsTableRow(_ line: NSRange, of text: NSString) -> Bool {
        var index = line.location
        while index < NSMaxRange(line), text.character(at: index) == Character.space { index += 1 }
        return index < NSMaxRange(line) && text.character(at: index) == Character.pipe
    }

    // MARK: - Marks in a line

    /// The tokens of one line outside a code block, relative to its start.
    static func tokens(in line: String) -> [Token] {
        let characters = Array(line.utf16)
        guard characters.contains(where: isMark) || startsNumbered(characters) else { return [] }
        return MarkdownSourceSyntaxTokenizer.tokens(in: hidingLiteralMarks(in: characters))
    }

    /// The page hides marks, so a mark that is really part of a word must not
    /// be taken for one: `file_name_v2` has no italics, and `\*` is an
    /// asterisk. A letter takes the place of each, so every range still fits.
    private static func hidingLiteralMarks(in original: [unichar]) -> String {
        var characters = original
        var index = 0
        while index < characters.count {
            let character = characters[index]
            switch character {
            case Character.backtick:
                // Code is literal already.
                let end = endOfRun(at: index, in: characters)
                index = endOfCodeSpan(from: end, length: end - index, in: characters) ?? end
            case Character.backslash where index + 1 < characters.count && isPunctuation(characters[index + 1]):
                characters[index] = Character.placeholder
                characters[index + 1] = Character.placeholder
                index += 2
            case Character.underscore:
                let end = endOfRun(at: index, in: characters)
                if index > 0, end < characters.count, isWord(characters[index - 1]), isWord(characters[end]) {
                    for position in index..<end { characters[position] = Character.placeholder }
                }
                index = end
            default:
                index += 1
            }
        }
        return String(decoding: characters, as: UTF16.self)
    }

    private static func endOfRun(at start: Int, in characters: [unichar]) -> Int {
        var end = start
        while end < characters.count, characters[end] == characters[start] { end += 1 }
        return end
    }

    private static func endOfCodeSpan(from start: Int, length: Int, in characters: [unichar]) -> Int? {
        var index = start
        while index < characters.count {
            guard characters[index] == Character.backtick else { index += 1; continue }
            let end = endOfRun(at: index, in: characters)
            if end - index == length { return end }
            index = end
        }
        return nil
    }

    // MARK: - Outline

    /// Every heading outside a code block, in order.
    static func headings(in text: NSString) -> [Heading] {
        var headings: [Heading] = []
        var fence: Fence?
        forEachLine(of: text, in: NSRange(location: 0, length: text.length)) { _, line in
            let result = read(line, of: text, inside: fence)
            fence = result.fence
            guard result.kind == .text, line.length > 0,
                  text.character(at: line.location) == Character.hash else { return }
            if let heading = heading(line, of: text) { headings.append(heading) }
        }
        return headings
    }

    private static func heading(_ line: NSRange, of text: NSString) -> Heading? {
        let source = text.substring(with: line)
        let tokens = tokens(in: source)
        guard let marker = tokens.first, marker.kind == .headingMarker else { return nil }
        let title = NSMutableString(string: source)
        for token in tokens.reversed() where isMarker(token.kind) {
            title.deleteCharacters(in: token.range)
        }
        let shown = (title as String).trimmingCharacters(in: .whitespaces)
        guard !shown.isEmpty else { return nil }
        let level = (source.prefix { $0 == "#" }).count
        return Heading(title: shown, level: level, location: line.location)
    }

    /// Calls `body` with each line and the same line without its line break.
    static func forEachLine(of text: NSString, in range: NSRange, _ body: (_ line: NSRange, _ content: NSRange) -> Void) {
        var position = range.location
        while position < NSMaxRange(range) {
            var start = 0, end = 0, contentsEnd = 0
            text.getLineStart(&start, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: position, length: 0))
            body(NSRange(location: start, length: end - start), NSRange(location: start, length: contentsEnd - start))
            guard end > position else { return }
            position = end
        }
    }

    /// The tokens that are marks, as opposed to the text they mark.
    static func isMarker(_ kind: MarkdownSourceSyntaxTokenizer.Kind) -> Bool {
        switch kind {
        case .headingMarker, .blockquoteMarker, .codeFenceMarker, .codeSpanMarker, .emphasisMarker, .linkBracket, .linkURL:
            true
        case .heading, .listMarker, .divider, .codeBlockLine, .codeSpan, .bold, .italic, .strikethrough, .linkLabel:
            false
        }
    }

    // MARK: - Characters

    private enum Character {
        static let space: unichar = 0x20
        static let hash: unichar = 0x23
        static let backslash: unichar = 0x5C
        static let underscore: unichar = 0x5F
        static let backtick: unichar = 0x60
        static let pipe: unichar = 0x7C
        static let tilde: unichar = 0x7E
        static let placeholder: unichar = 0x78
    }

    private static let marks = Set("#*_`~[>+-".utf16)

    private static func isMark(_ character: unichar) -> Bool { marks.contains(character) }

    private static func startsNumbered(_ characters: [unichar]) -> Bool {
        guard let first = characters.first(where: { $0 != Character.space && $0 != 0x09 }) else { return false }
        return (0x30...0x39).contains(first)
    }

    private static func isPunctuation(_ character: unichar) -> Bool {
        (0x21...0x2F).contains(character) || (0x3A...0x40).contains(character)
            || (0x5B...0x60).contains(character) || (0x7B...0x7E).contains(character)
    }

    private static func isWord(_ character: unichar) -> Bool {
        guard let scalar = Unicode.Scalar(character) else { return false }
        return CharacterSet.alphanumerics.contains(scalar)
    }
}
