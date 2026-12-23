import Foundation

/// Files a request names only because a command in it writes them to a
/// temporary or hidden settings folder:
///
///     Show me the output of: cd /tmp/check && echo '{}' > profiles.yml && dbt debug
///
/// What the person wants is the command's result. The file is one of its
/// steps, and it is not in the workspace, so asking for it as a deliverable
/// fails a run that did everything it was asked.
///
/// The rule is narrow on purpose: every place the request names the file has to
/// be in such a folder, and none of its steps may save, copy or move it. When
/// the folder is in doubt the file is still owed.
enum ShellCommandScratchFiles {
    /// Lowercased names, as `TaskDeliverableExpectation` compares them.
    static func filenames(in text: String) -> Set<String> {
        // A pasted log is no command to follow, and following one this long
        // takes seconds.
        guard text.utf8.count <= 16_000, text.contains(">") || text.contains("tee "),
              text.range(of: #"tmp|/dev/shm|/\."#, options: [.regularExpression, .caseInsensitive]) != nil
        else { return [] }
        let texts = text.components(separatedBy: .newlines)
        guard texts.allSatisfy({ $0.utf8.count <= 4_000 }) else { return [] }
        let lines = texts.map(Line.init)
        // Only names with an extension: those are the ones asked for, and a
        // plain word could be part of what the person wrote.
        let written = Set(lines.flatMap(\.scratchWrites).map(\.filename))
            .filter { !($0 as NSString).pathExtension.isEmpty }
        return written.filter { name in !lines.contains { $0.asksFor(name) } }
    }

    /// `text` without those names, for a check that reads words such as
    /// `make` and `html` as a request for a page.
    static func removingFilenames(from text: String) -> String {
        filenames(in: text).reduce(text) { rest, name in
            places(of: name, in: rest).reversed().reduce(into: rest) { $0.removeSubrange($1) }
        }
    }

    /// Where `text` names the whole file: `report.md` is not in
    /// `final-report.md`, and is in `**report.md**` and before a full stop.
    private static func places(of filename: String, in text: String) -> [Range<String.Index>] {
        func isPartOfName(_ character: Character) -> Bool {
            character.isLetter || character.isNumber || "_-.".contains(character)
        }
        var found: [Range<String.Index>] = []
        var start = text.startIndex
        while let range = text.range(of: filename, options: .caseInsensitive, range: start..<text.endIndex) {
            start = range.upperBound
            if let before = text[..<range.lowerBound].last, isPartOfName(before) { continue }
            let after = text[range.upperBound...].prefix(2)
            if let next = after.first, isPartOfName(next), next != "." || after.dropFirst().first.map(isPartOfName) == true {
                continue
            }
            found.append(range)
        }
        return found
    }

    private static let plainMove = try? NSRegularExpression(
        pattern: #"(?:^\s*(?:[-*$]\s+|\d+[.)]\s+)?|&&\s*|[;:.(]\s*|["'`])cd[ \t]+["']?([^\s"'`|&;<>()]+)["']?(?=\s*&&)"#)
    private static let anyMove = try? NSRegularExpression(
        pattern: #"(?<![\w./-])(?:cd|pushd|popd)(?![\w./-])(?:[ \t]+["']?[^\s"'`|&;<>()]+["']?(?=\s*&&))?"#)
    private static let redirection = try? NSRegularExpression(
        pattern: #">>?\|?\s*["']?([^\s"'`|&;<>()]+)"#)
    private static let tee = try? NSRegularExpression(
        pattern: #"(?<![\w./-])tee((?:[ \t]+(?!(?:and|then)\b)["']?[^\s"'`|&;<>(),]+["']?)+)"#)
    private static let word = try? NSRegularExpression(
        pattern: #"([^\s"'`|&;<>()]+)"#)

    private static let elsewhere = try? NSRegularExpression(
        pattern: #"(?<![\w./-])(?:docker|podman|nerdctl|kubectl|ssh)[ \t][^&]*"#)

    /// One line of the request. A `cd` counts only as a step of its own that
    /// `&&` joins to the next, and only for the rest of that chain: anywhere
    /// else the command may go on in the folder it started in.
    private struct Line {
        struct Mention {
            let range: Range<String.Index>
            let text: String
            let isScratch: Bool
            var filename: String { (text as NSString).lastPathComponent }
        }

        /// Words written to with `>` or `tee`, in a scratch folder.
        let scratchWrites: [Mention]
        /// Every other word.
        private let others: [Mention]
        /// The line without the scratch writes, one step of it at a time.
        private let steps: [String]

        init(_ line: String) {
            let scopes = Scopes(line)
            var plain: [String.Index: String] = [:]
            for move in ShellCommandScratchFiles.matches(of: ShellCommandScratchFiles.plainMove, in: line) {
                // After `:` or `.` it is a command, unless it is still text
                // that `echo` prints.
                let before = ".:".contains(line[move.whole.lowerBound])
                    ? line[..<move.whole.lowerBound].components(separatedBy: "&&").last ?? "" : ""
                guard let folder = move.group,
                      before.range(of: #"\b(?:echo|printf)\b"#, options: .regularExpression) == nil else { continue }
                plain[move.whole.upperBound] = String(line[folder])
            }
            // Every other `cd`, one with an option among them, leaves it
            // unknown where the command goes.
            let moves = ShellCommandScratchFiles.matches(
                of: ShellCommandScratchFiles.anyMove, in: line
            ).map { (start: $0.whole.lowerBound, folder: plain[$0.whole.upperBound] ?? "-") }
            // A container or another computer has folders of its own.
            let elsewhere = ShellCommandScratchFiles.matches(
                of: ShellCommandScratchFiles.elsewhere, in: line).map(\.whole)
            func isScratch(_ path: String, at word: Range<String.Index>) -> Bool {
                let start = word.lowerBound
                let counts = !elsewhere.contains { $0.contains(start) }
                let folder = moves.reduce("") { folder, move in
                    guard counts, move.start < start else { return folder }
                    switch scopes.reach(of: move.start, at: word) {
                    case .ended: return folder
                    case .unclear: return ""
                    case .counts:
                        return move.folder.hasPrefix("-") ? "" : ShellCommandScratchFiles.resolve(move.folder, in: folder)
                    }
                }
                return !path.hasPrefix("-") && ShellCommandScratchFiles.isScratch(
                    ShellCommandScratchFiles.resolve(path, in: folder))
            }

            let targets = ShellCommandScratchFiles.matches(of: ShellCommandScratchFiles.redirection, in: line).compactMap(\.group)
                + ShellCommandScratchFiles.matches(of: ShellCommandScratchFiles.tee, in: line).compactMap(\.group)
            var writes: [Mention] = []
            var others: [Mention] = []
            for word in ShellCommandScratchFiles.matches(of: ShellCommandScratchFiles.word, in: line).compactMap(\.group) {
                // `--out=file` and `host:file`; a full stop may end a sentence.
                let path = String(line[word]).lowercased()
                    .components(separatedBy: CharacterSet(charactersIn: "=:")).last { !$0.isEmpty } ?? ""
                let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: ",!?"))
                let text = trimmed.hasSuffix(".") ? String(trimmed.dropLast()) : trimmed
                let mention = Mention(range: word, text: text, isScratch: isScratch(text, at: word))
                if mention.isScratch, targets.contains(where: { $0.overlaps(word) }) {
                    writes.append(mention)
                } else {
                    others.append(mention)
                }
            }
            scratchWrites = writes
            self.others = others
            var rest = line
            for write in writes.reversed() { rest.replaceSubrange(write.range, with: " ") }
            steps = rest.lowercased().replacingOccurrences(
                of: #"&&|\|\||;|\.\s+|,\s+|\s+(?:and|then)\s+"#, with: "\n", options: .regularExpression
            ).components(separatedBy: .newlines)
        }

        /// Whether the line names the file outside the scratch folders, or
        /// asks to save, copy, move or deliver it.
        func asksFor(_ filename: String) -> Bool {
            func names(_ text: String) -> Bool { !ShellCommandScratchFiles.places(of: filename, in: text).isEmpty }
            if others.contains(where: { !$0.isScratch && names($0.text) }) { return true }
            return steps.contains { step in
                names(step) && step.range(
                    of: #"\b(?:cp|mv|copy|move|write|create|build|make|generate|save|produce|keep|deliver|attach|give|send|deliverables?|required?)\b|\boutput(?:s| files?)?\s*:"#,
                    options: .regularExpression
                ) != nil
            }
        }
    }

    /// Where parentheses, quotes and chains of `&&` begin and end: a `cd`
    /// inside a subshell, or inside the quoted command of another shell, ends
    /// with it, and so does one before `||`, `;`, `&` or the end of a sentence.
    private struct Scopes {
        private struct Level {
            let id: Int
            /// Changes where a chain of `&&` ends inside this level.
            var chain: Int
            let mark: Character
            /// The first character inside.
            let start: String.Index
            var isQuote: Bool { "'\"`".contains(mark) }
        }

        private let line: String
        private var changes: [(start: String.Index, open: [Level])] = []

        init(_ line: String) {
            self.line = line
            var open = [Level(id: 0, chain: 0, mark: " ", start: line.startIndex)]
            var next = 1
            var previous: Character = " "
            for index in line.indices {
                let character = line[index]
                let following = line.index(after: index)
                defer { previous = character }
                switch character {
                case "(":
                    open.append(Level(id: next, chain: next, mark: character, start: following))
                case ")":
                    guard open.last?.mark == "(" else { continue }
                    open.removeLast()
                case ";", "|", "&", ".":
                    let joined: Character? = following < line.endIndex ? line[following] : nil
                    switch character {
                    case "|": // `a | b` stays in the chain, `a || b` does not.
                        guard previous == "|" else { continue }
                    case "&": // Not `&&`, `>&2` or `&>`.
                        guard previous != "&", joined != "&", previous != ">", joined != ">" else { continue }
                    case ".": // The end of a sentence, not `--dir .` or `ls ..`.
                        guard joined?.isWhitespace == true, !previous.isWhitespace, previous != "." else { continue }
                    default:
                        break
                    }
                    open[open.count - 1].chain = next
                case "'" where previous.isLetter && following < line.endIndex && line[following].isLetter:
                    continue // An apostrophe, as in "don't".
                case "'", "\"", "`":
                    if let start = open.lastIndex(where: { $0.mark == character }) {
                        open.removeSubrange(start...)
                    } else {
                        open.append(Level(id: next, chain: next, mark: character, start: following))
                    }
                default:
                    continue
                }
                next += 1
                changes.append((following, open))
            }
        }

        enum Reach {
            /// The `cd` ran in the shell that writes the word.
            case counts
            /// It may have, or it may have failed.
            case unclear
            /// Its subshell or quoted command is over.
            case ended
        }

        /// How far a `cd` at `start` reaches. Text in quotes can be a command
        /// for a shell that runs somewhere else, so it is unclear there;
        /// quotes around the word alone are only quotes.
        func reach(of start: String.Index, at word: Range<String.Index>) -> Reach {
            let outer = scope(at: start)
            var inner = scope(at: word.lowerBound)
            if let last = inner.last, last.isQuote, last.start == word.lowerBound, last.id != outer.last?.id,
               scope(at: word.upperBound).last?.id == last.id, isQuote(at: word.upperBound) {
                inner.removeLast()
            }
            guard inner.map(\.id).starts(with: outer.map(\.id)) else { return .ended }
            let isSameChain = inner.map(\.chain).starts(with: outer.map(\.chain))
            return isSameChain && !inner.dropFirst(outer.count).contains(where: \.isQuote) ? .counts : .unclear
        }

        private func isQuote(at index: String.Index) -> Bool {
            index < line.endIndex && "'\"`".contains(line[index])
        }

        private func scope(at index: String.Index) -> [Level] {
            changes.last { $0.start <= index }?.open ?? [Level(id: 0, chain: 0, mark: " ", start: line.startIndex)]
        }
    }

    private static func resolve(_ path: String, in folder: String) -> String {
        let isRooted = path.hasPrefix("/") || path.hasPrefix("~") || path.hasPrefix("$")
        return isRooted || folder.isEmpty ? path : folder + "/" + path
    }

    private static func isScratch(_ path: String) -> Bool {
        guard !path.components(separatedBy: "/").contains("..") else { return false }
        return path.range(
            of: #"^(?:/(?:private/)?(?:var/)?tmp|/dev/shm|\$\{?TMPDIR\}?|(?:~|\$\{?HOME\}?|/root)/\.[^/]+)/."#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private static func matches(
        of pattern: NSRegularExpression?, in line: String
    ) -> [(whole: Range<String.Index>, group: Range<String.Index>?)] {
        guard let pattern else { return [] }
        return pattern.matches(in: line, range: NSRange(line.startIndex..., in: line)).compactMap { match in
            Range(match.range, in: line).map {
                ($0, match.numberOfRanges > 1 ? Range(match.range(at: 1), in: line) : nil)
            }
        }
    }
}
