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
        guard text.contains(">") || text.contains("tee ") else { return [] }
        let lines = text.components(separatedBy: .newlines).map(Line.init)
        let written = Set(lines.flatMap(\.scratchWrites).map(\.filename))
        return written.filter { name in !lines.contains { $0.asksFor(name) } }
    }

    /// One line of the request. A `cd` counts until its line ends.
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
            // Without a folder, or with an option such as `-`, it is unknown
            // where the command goes; `~` is no scratch folder.
            let moves = ShellCommandScratchFiles.matches(of: #"(?<![\w./-])cd\b(?:[ \t]+["']?([^\s"'`|&;<>()]+))?"#, in: line).map { match in
                (start: match.whole.lowerBound, folder: match.group.map { String(line[$0]) } ?? "~")
            }
            func isScratch(_ path: String, at start: String.Index) -> Bool {
                let folder = moves
                    .filter { $0.start < start && scopes.isOpen($0.start, at: start) }
                    .reduce("") { $1.folder.hasPrefix("-") ? "" : ShellCommandScratchFiles.resolve($1.folder, in: $0) }
                return !path.hasPrefix("-") && ShellCommandScratchFiles.isScratch(
                    ShellCommandScratchFiles.resolve(path, in: folder))
            }

            let targets = ShellCommandScratchFiles.matches(of: #">>?\|?\s*["']?([^\s"'`|&;<>()]+)"#, in: line).compactMap(\.group)
                + ShellCommandScratchFiles.matches(of: #"(?<![\w./-])tee((?:[ \t]+["']?[^\s"'`|&;<>()]+["']?)+)"#, in: line).compactMap(\.group)
            var writes: [Mention] = []
            var others: [Mention] = []
            for word in ShellCommandScratchFiles.matches(of: #"([^\s"'`|&;<>()]+)"#, in: line).compactMap(\.group) {
                // `--out=file` and `host:file`; a full stop may end a sentence.
                let path = String(line[word]).lowercased()
                    .components(separatedBy: CharacterSet(charactersIn: "=:")).last { !$0.isEmpty } ?? ""
                let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: ",!?"))
                let text = trimmed.hasSuffix(".") ? String(trimmed.dropLast()) : trimmed
                let mention = Mention(range: word, text: text, isScratch: isScratch(text, at: word.lowerBound))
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
        /// asks to save, copy or move it.
        func asksFor(_ filename: String) -> Bool {
            if others.contains(where: { !$0.isScratch && $0.text.contains(filename) }) { return true }
            return steps.contains { step in
                step.contains(filename) && step.range(
                    of: #"\b(?:cp|mv|copy|move|write|create|build|make|generate|save|produce|keep|deliver|attach|give|send)\b"#,
                    options: .regularExpression
                ) != nil
            }
        }
    }

    /// Where parentheses and quotes open and close: a `cd` inside a subshell,
    /// or inside the quoted command of another shell, ends with it.
    private struct Scopes {
        private var changes: [(start: String.Index, open: [Int])] = []

        init(_ line: String) {
            var open: [(id: Int, mark: Character)] = []
            var next = 0
            var previous: Character = " "
            for index in line.indices {
                let character = line[index]
                let following = line.index(after: index)
                defer { previous = character }
                switch character {
                case "(":
                    open.append((next, character))
                case ")":
                    guard open.last?.mark == "(" else { continue }
                    open.removeLast()
                case "'" where previous.isLetter && following < line.endIndex && line[following].isLetter:
                    continue // An apostrophe, as in "don't".
                case "'", "\"", "`":
                    if let start = open.lastIndex(where: { $0.mark == character }) {
                        open.removeSubrange(start...)
                    } else {
                        open.append((next, character))
                    }
                default:
                    continue
                }
                next += 1
                changes.append((following, open.map(\.id)))
            }
        }

        /// Whether what was open at `start` is still open at `index`.
        func isOpen(_ start: String.Index, at index: String.Index) -> Bool {
            scope(at: index).starts(with: scope(at: start))
        }

        private func scope(at index: String.Index) -> [Int] {
            changes.last { $0.start <= index }?.open ?? []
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
        of pattern: String, in line: String
    ) -> [(whole: Range<String.Index>, group: Range<String.Index>?)] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: line, range: NSRange(line.startIndex..., in: line)).compactMap { match in
            Range(match.range, in: line).map { ($0, Range(match.range(at: 1), in: line)) }
        }
    }
}
