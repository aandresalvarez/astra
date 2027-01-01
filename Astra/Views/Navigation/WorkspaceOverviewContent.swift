import Foundation

/// One of the cards under the composer: what a workspace has, and the one verb
/// that opens the page behind it.
struct WorkspaceOverviewCard: Identifiable, Equatable {
    let section: WorkspaceSection
    let verb: String
    let lines: [String]
    /// The text says what the page is for instead of what is in it.
    var isInvitation = false
    /// Only for Files, and only when new tasks do not start in the main folder.
    var newTaskFolder: WorkspaceNewTaskFolder?

    var id: WorkspaceSection { section }
    var title: String { section.title }
}

/// The capabilities a workspace has on, by name. `unlistedCount` is what is on
/// but has no name to show, such as a plugin that left the library.
struct WorkspaceOverviewCapabilities: Equatable {
    var names: [String] = []
    var unlistedCount = 0
}

/// Which cards the Overview shows and what they say. An empty workspace reads
/// as a short description of each page, never as setup left to do.
enum WorkspaceOverviewCards {
    /// Folders and apps are listed one per line, up to this many.
    static let maximumLines = 3

    static func cards(
        instructions: String,
        memoryCount: Int,
        capabilities: WorkspaceOverviewCapabilities?,
        folders: [String],
        newTaskFolder: WorkspaceNewTaskFolder? = nil,
        apps: [String]
    ) -> [WorkspaceOverviewCard] {
        var cards = [
            context(instructions: instructions, memoryCount: memoryCount),
            self.capabilities(capabilities),
            files(folders, newTaskFolder: newTaskFolder)
        ]
        if !apps.isEmpty {
            cards.append(WorkspaceOverviewCard(section: .apps, verb: "See all", lines: capped(apps)))
        }
        return cards
    }

    /// An archived workspace shows what it has. A card that invites the person
    /// to add something has no place there, and nothing can be edited.
    static func forReading(_ cards: [WorkspaceOverviewCard]) -> [WorkspaceOverviewCard] {
        cards.filter { !$0.isInvitation }.map {
            WorkspaceOverviewCard(
                section: $0.section, verb: $0.verb == editVerb ? WorkspaceArchiveWords.see : $0.verb, lines: $0.lines
            )
        }
    }

    private static let editVerb = "Edit"

    private static func context(instructions: String, memoryCount: Int) -> WorkspaceOverviewCard {
        let preview = WorkspaceContextPreview.text(from: instructions)
        if !preview.isEmpty {
            return WorkspaceOverviewCard(section: .context, verb: editVerb, lines: [preview])
        }
        if memoryCount > 0 {
            let facts = memoryCount == 1 ? "1 remembered fact" : "\(memoryCount) remembered facts"
            return WorkspaceOverviewCard(section: .context, verb: editVerb, lines: [facts])
        }
        return WorkspaceOverviewCard(
            section: .context,
            verb: "Write",
            lines: ["Tell ASTRA how to work here. Every task follows it."],
            isInvitation: true
        )
    }

    /// `nil` is "not known yet": the card then says nothing rather than claim
    /// that nothing is on.
    private static func capabilities(_ capabilities: WorkspaceOverviewCapabilities?) -> WorkspaceOverviewCard {
        guard let capabilities else {
            return WorkspaceOverviewCard(section: .capabilities, verb: "See all", lines: [])
        }
        let unlisted = capabilities.unlistedCount
        if !capabilities.names.isEmpty {
            let names = capabilities.names.joined(separator: ", ")
            return WorkspaceOverviewCard(
                section: .capabilities,
                verb: "See all",
                lines: [unlisted > 0 ? "\(names) and \(unlisted) more" : names]
            )
        }
        if unlisted > 0 {
            return WorkspaceOverviewCard(
                section: .capabilities,
                verb: "See all",
                lines: [unlisted == 1 ? "1 capability is on" : "\(unlisted) capabilities are on"]
            )
        }
        return WorkspaceOverviewCard(
            section: .capabilities,
            verb: "Add",
            lines: ["Skills, accounts and tools that the tasks here can use."],
            isInvitation: true
        )
    }

    private static func files(_ folders: [String], newTaskFolder: WorkspaceNewTaskFolder?) -> WorkspaceOverviewCard {
        guard !folders.isEmpty else {
            return WorkspaceOverviewCard(
                section: .files,
                verb: "Open",
                lines: ["Folders and servers where the tasks here can work."],
                isInvitation: true
            )
        }
        return WorkspaceOverviewCard(
            section: .files, verb: "Open", lines: capped(folders), newTaskFolder: newTaskFolder
        )
    }

    /// The last line gives the rest a count, and never stands for a single name.
    private static func capped(_ names: [String]) -> [String] {
        guard names.count > maximumLines else { return names }
        let shown = names.prefix(maximumLines - 1)
        return shown + ["\(names.count - shown.count) more"]
    }
}

/// The start of a workspace's instructions as plain text. Instructions can be
/// very long and this runs in a view body, so only the start is ever read.
enum WorkspaceContextPreview {
    static let sourceLimit = 1_200
    static let maximumLength = 200
    static let maximumLines = 4

    static func text(from instructions: String) -> String {
        var lines: [String] = []
        var length = 0
        for line in excerpt(of: instructions).split(whereSeparator: \.isNewline) {
            let plain = plainText(line)
            guard !plain.isEmpty else { continue }
            lines.append(plain)
            length += plain.count
            if lines.count == maximumLines || length >= maximumLength { break }
        }
        return shortened(lines.joined(separator: "\n"))
    }

    /// The only part of the instructions that is looked at.
    static func excerpt(of instructions: String) -> Substring {
        instructions.drop(while: \.isWhitespace).prefix(sourceLimit)
    }

    /// One line without its Markdown marks. Empty for a line that is only marks:
    /// a code fence, a rule or the line under a table's header.
    private static func plainText(_ line: Substring) -> String {
        var rest = line.drop(while: \.isWhitespace)
        if rest.hasPrefix("```") || rest.hasPrefix("~~~") { return "" }
        guard rest.contains(where: { !"-*_=|:> \t".contains($0) }) else { return "" }
        if rest.hasPrefix("|") {
            let cells = rest.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            rest = Substring(cells.filter { !$0.isEmpty }.joined(separator: " · "))
        }
        rest = withoutBlockMarks(rest)
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        let source = String(rest)
        let parsed = (try? AttributedString(markdown: source, options: options)).map { String($0.characters) }
        return (parsed ?? source).trimmingCharacters(in: .whitespaces)
    }

    /// Heading, quote, list, numbering and checkbox marks, in any nesting.
    private static func withoutBlockMarks(_ line: Substring) -> Substring {
        var rest = line
        while true {
            let start = rest.startIndex
            let marks = rest.prefix { $0 == "#" }
            if (1...6).contains(marks.count), rest.dropFirst(marks.count).first?.isWhitespace ?? true {
                rest = rest.dropFirst(marks.count)
            } else if rest.hasPrefix(">") {
                rest = rest.dropFirst()
            } else if let first = rest.first, "-*+".contains(first), rest.dropFirst().first?.isWhitespace == true {
                rest = rest.dropFirst()
            } else if rest.hasPrefix("[ ] ") || rest.lowercased().hasPrefix("[x] ") {
                rest = rest.dropFirst(3)
            } else {
                let digits = rest.prefix { $0.isNumber }
                let afterDigits = rest.dropFirst(digits.count)
                if (1...3).contains(digits.count), let mark = afterDigits.first, mark == "." || mark == ")",
                   afterDigits.dropFirst().first?.isWhitespace == true {
                    rest = afterDigits.dropFirst()
                }
            }
            guard rest.startIndex != start else { return rest }
            rest = rest.drop(while: \.isWhitespace)
        }
    }

    private static func shortened(_ text: String) -> String {
        guard text.count > maximumLength else { return text }
        let cut = text.prefix(maximumLength)
        let lastSpace = cut.lastIndex(where: \.isWhitespace) ?? cut.endIndex
        return cut[..<lastSpace].trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }
}

/// How many cards share a row.
enum WorkspaceOverviewCardColumns {
    static let spacing: CGFloat = 14
    /// The longest title and its verb fit in one line.
    static let minimumCardWidth: CGFloat = 220

    /// The most columns that fit and leave no gap in the last row, so three
    /// cards go from one row to a stack, and four pass through two rows of two.
    static func count(cards: Int, width: CGFloat) -> Int {
        guard cards > 1 else { return 1 }
        for columns in stride(from: cards, to: 1, by: -1) where cards.isMultiple(of: columns) {
            let needed = CGFloat(columns) * minimumCardWidth + CGFloat(columns - 1) * spacing
            if width >= needed { return columns }
        }
        return 1
    }
}
