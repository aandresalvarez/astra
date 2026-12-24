import Foundation

/// Takes the commands a request asks to run out of its text, so the files they
/// read are not mistaken for files the request asks for.
///
/// `TaskDeliverableExpectation` infers deliverables from prose: once a line
/// says "output" or "create", every file name on it is owed. A command quoted
/// in that line is not prose, and its arguments ("cat /lock.txt", "python
/// build.py") are inputs. Each command is replaced by `marker`, followed only by
/// the files it writes, which stay subject to the rules for the words around it.
///
/// Anything not clearly a command is left alone, so wording this does not
/// recognize still owes what it owed before.
enum DeliverableCommandText {
    /// Stands where a command was: not a letter, a number, or a file name.
    static let marker = "\u{FFFC}"

    /// Joins separate instructions on one line without letting a command that
    /// ends one of them run into the next.
    static let instructionBoundary = " \u{2063} "

    /// One output line per input line.
    static func removingCommands(from text: String) -> String {
        guard matches(text, hintPattern) else { return text }

        var result: [String] = []
        var followsIntroduction = false
        var fence: Fence?
        let lines = text.components(separatedBy: "\n")
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```"), !trimmed.dropFirst(3).contains("```") {
                if fence == nil {
                    let language = trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces).lowercased()
                    let isShell = shellLanguages.contains(language)
                    if lines[(index + 1)...].contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }) {
                        fence = isShell ? .shell : (language.isEmpty && followsIntroduction ? .introduced : .other)
                    } else {
                        // Never closed: what follows may go on past the commands.
                        followsIntroduction = followsIntroduction || isShell
                    }
                } else {
                    fence = nil
                    followsIntroduction = false
                }
                result.append(line)
                continue
            }
            guard !trimmed.isEmpty, fence != .other else {
                result.append(line)
                continue
            }
            if fence == .shell {
                result.append(replacement(for: line))
                continue
            }

            guard followsIntroduction || matches(line, hintPattern) else {
                result.append(line)
                continue
            }
            let rewritten = replacingCommands(in: line, startsWithCommand: followsIntroduction)
            if !rewritten.contains(marker), fence == nil { followsIntroduction = false }
            if announcesCommands(trimmed) { followsIntroduction = true }
            result.append(rewritten)
        }
        return result.joined(separator: "\n")
    }

    /// Takes out the absolute paths a line says to read ("read /srv/a.csv",
    /// "from /srv/a.csv and /srv/b.csv"): they already exist elsewhere. The
    /// verb stays, so what follows ("… and b.csv") still reads as an input.
    static func removingReadPaths(from line: String) -> String {
        line.replacingOccurrences(of: readPathPattern, with: "$1 \(marker)", options: .regularExpression)
    }

    // MARK: - Finding commands

    private enum Fence { case shell, introduced, other }

    private enum Position {
        /// Right after "run" or "output of": a bare script counts too.
        case introduced
        /// After a colon, in a list or in backticks, or joined to the command
        /// before it. "test results.csv" there may well be a file's name.
        case possible
    }

    private static func replacingCommands(in line: String, startsWithCommand: Bool) -> String {
        let text = replacingQuotedCommands(in: line, startsWithCommand: startsWithCommand)
        var result = ""
        var cursor = text.startIndex

        func takeCommand(at start: String.Index, _ position: Position) {
            guard start >= cursor, let end = commandEnd(in: text, from: start, position) else { return }
            result += text[cursor..<start] + replacement(for: String(text[start..<end]))
            cursor = end
        }

        if startsWithCommand,
           let prefix = text.range(of: #"^\s*(?:(?:[-*+]|\d+[.)])\s+)?(?:\$\s+)?"#, options: .regularExpression) {
            takeCommand(at: prefix.upperBound, .possible)
        }
        let wholeLine = NSRange(text.startIndex..., in: text)
        for match in introductionExpression?.matches(in: text, range: wholeLine) ?? [] {
            guard let introduction = Range(match.range, in: text) else { continue }
            guard introduction.lowerBound >= cursor else { continue }
            // The clause before it is enough, and a pasted line can be very long.
            let before = String(text[..<introduction.lowerBound].suffix(300))
            let start = introduction.upperBound
            guard !runsRequestedScript(text[start...].prefix(200), after: before, introduction: text[introduction]) else {
                continue
            }
            if text[introduction].hasPrefix(":") {
                // "Run the generator, output: client.py" names a file, not a command.
                if introducesCommand(before) { takeCommand(at: start, .possible) }
            } else {
                takeCommand(at: start, .introduced)
            }
        }
        return result + text[cursor...]
    }

    private static func replacingQuotedCommands(in line: String, startsWithCommand: Bool) -> String {
        let parts = line.components(separatedBy: "`")
        guard parts.count > 1 else { return line }
        var result = ""
        for (index, part) in parts.enumerated() {
            guard !index.isMultiple(of: 2) else {
                result += part
                continue
            }
            // "Outputs:" and then "- `head count.csv`" lists a file.
            let listsFile = !startsWithCommand && matches(result, #"^\s*(?:[-*+]|\d+[.)])\s+$"#)
            let isCommand = !listsFile && isQuotedCommand(part, after: String(result.suffix(300)))
            result += isCommand ? replacement(for: part) : "`\(part)`"
        }
        return result
    }

    private static func isQuotedCommand(_ quoted: String, after text: String) -> Bool {
        let words = tokens(in: quoted[...])
        let introduction = text.range(of: introductionEndPattern, options: .regularExpression)
        guard !runsRequestedScript(quoted[...], after: text, introduction: introduction.map { text[$0] } ?? "") else {
            return false
        }
        // "save it as `head count.csv`" names a file with a space in it.
        return (introduction != nil || !matches(text, namePattern))
            && startsCommand(words, at: 0, introduction == nil ? .possible : .introduced)
    }

    /// "Create and run analysis.py", "write a program I can run with `python
    /// hello.py`": the command is how the requested file gets used. "Save the
    /// output of python gen.py" only runs it.
    private static func runsRequestedScript(_ command: Substring, after text: String, introduction: Substring) -> Bool {
        matches(text, creationPattern)
            && !matches(String(introduction), #"(?i)\bof\b"#)
            && matches(String(command), scriptCommandPattern)
    }

    /// "Run this:", or "Run the commands below and paste the output."
    private static func announcesCommands(_ line: String) -> Bool {
        if line.hasSuffix(":") { return introducesCommand(String(line.dropLast())) }
        return matches(line, #"(?i)\bcommands\b"#)
            && introducesCommand(line.trimmingCharacters(in: CharacterSet(charactersIn: ".")))
    }

    private static func introducesCommand(_ text: String) -> Bool {
        matches(text, commandIntroductionPattern)
    }

    private static func startsCommand(_ tokens: [Substring], at start: Int, _ position: Position) -> Bool {
        var index = start
        while index < tokens.count, matches(String(tokens[index]), assignmentPattern) { index += 1 }
        guard index < tokens.count else { return false }
        let word = tokens[index].trimmingCharacters(in: CharacterSet(charactersIn: ",;:.!?"))
        let next = index + 1 < tokens.count ? String(tokens[index + 1]) : ""
        // "python script analysis.py" describes a file; it is not a command.
        guard !describedFileNouns.contains(next.lowercased()) else { return false }

        let name = word.split(separator: "/").last.map(String.init) ?? word
        if programs.contains(name) {
            // "Run this task: make a website"
            if everydayVerbs.contains(name), ["a", "an", "the"].contains(next.lowercased()) { return false }
            return position == .introduced || !everydayVerbs.contains(name) || matches(next, #"^["'./~-]"#)
        }
        if matches(next, #"^--?[A-Za-z]"#), !proseWords.contains(word),
           matches(word, #"^[a-z~./][A-Za-z0-9_~./-]*$"#) {
            return true
        }
        if matches(word, #"^(?:~|\.{1,2})?/"#), !name.contains(".") { return true }
        return position == .introduced && matches(name, scriptPattern)
    }

    /// Where the command starting at `start` ends, or nil if none starts there.
    /// Reads only as far as the command goes, so a long line costs its length
    /// once and not once per command in it.
    private static func commandEnd(in text: String, from start: String.Index, _ position: Position) -> String.Index? {
        var length = 500
        while let limit = text.index(start, offsetBy: length, limitedBy: text.endIndex), limit < text.endIndex {
            let end = commandEnd(in: text[start..<limit], position)
            // An end near the limit may be the cut and not the command's own.
            if end.map({ text.distance(from: $0, to: limit) > 100 }) ?? true { return end }
            length *= 2
        }
        return commandEnd(in: text[start...], position)
    }

    private static func commandEnd(in text: Substring, _ position: Position) -> String.Index? {
        let tokens = tokens(in: text)
        guard let first = tokens.first else { return nil }

        // Run "cat /lock.txt" and …
        if let quote = first.first.flatMap({ closingQuotes[$0] }),
           let close = first.lastIndex(of: quote), close > first.startIndex {
            let inner = Self.tokens(in: first[first.index(after: first.startIndex)..<close])
            return startsCommand(inner, at: 0, position)
                ? text.index(after: close) : nil
        }

        guard startsCommand(tokens, at: 0, position) else { return nil }
        var wordInCommand = 0
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            if shellJoiners.contains(String(token)) {
                wordInCommand = 0
                index += 1
                continue
            }
            let next = index + 1 < tokens.count ? tokens[index + 1] : ""
            if index > 0, endsBefore(token, followedBy: next, wordInCommand: wordInCommand) {
                guard let resumed = nextCommand(in: tokens, from: index), resumed > index else {
                    return tokens[index - 1].endIndex
                }
                (index, wordInCommand) = (resumed, 0)
                continue
            }
            if let end = sentenceEnd(in: token) {
                guard let resumed = nextCommand(in: tokens, from: index + 1) else { return end }
                (index, wordInCommand) = (resumed, 0)
                continue
            }
            wordInCommand += 1
            index += 1
        }
        return tokens.last?.endIndex
    }

    /// The next command in "cat a.txt; pwd" or "cat a.txt, and then head b.txt".
    private static func nextCommand(in tokens: [Substring], from start: Int) -> Int? {
        var index = start
        while index < tokens.count, ["and", "then", ";"].contains(tokens[index].lowercased()) { index += 1 }
        return startsCommand(tokens, at: index, .possible) ? index : nil
    }

    /// Whether prose goes on at `token`: "… and save it as report.md".
    private static func endsBefore(_ token: Substring, followedBy next: Substring, wordInCommand: Int) -> Bool {
        if token == marker || token == "\u{2063}" || token.hasPrefix("`") || token.hasPrefix("(") { return true }
        let word = token.lowercased().trimmingCharacters(in: .punctuationCharacters)
        // "after running pwd create report.md", "… write a summary"
        let namesResult = matches(String(next), #"^(?:an?|the|it)$|^[^-].*\.[A-Za-z]{1,5}\b"#)
        if ["output", "outputs", "save"].contains(word), !token.hasPrefix("-") {
            // `terraform output`, `docker save`
            return wordInCommand != 1 || namesResult
        }
        // `dbt build models.yml` is all command.
        if namesResult, matches(word, "^(?:\(creationVerbs))$"),
           wordInCommand > 1 || !["build", "make"].contains(word) {
            return true
        }
        return proseWords.contains(token.lowercased()) || ["-", "–", "—", "→", "->", "=>", "="].contains(String(token))
    }

    /// The end of the text before the punctuation that closes a clause.
    private static func sentenceEnd(in token: Substring) -> String.Index? {
        guard token.count > 1, let last = token.last else { return nil }
        let end = token.index(before: token.endIndex)
        switch last {
        case ";", "?", "!", ":": return end
        // `cut -d, -f1`
        case ",": return matches(String(token), "^-[A-Za-z],$") ? nil : end
        case ")": return token.contains("(") ? nil : end
        // "." and ".." are folders.
        case ".": return token.hasSuffix("..") || token.hasSuffix("/.") ? nil : end
        default: return nil
        }
    }

    /// Splits at white space outside quotes, as a shell would.
    private static func tokens(in text: Substring) -> [Substring] {
        var tokens: [Substring] = []
        var index = text.startIndex
        while index < text.endIndex {
            guard !text[index].isWhitespace else {
                index = text.index(after: index)
                continue
            }
            let start = index
            while index < text.endIndex, !text[index].isWhitespace {
                let character = text[index]
                let opensWord = index == start || text[text.index(before: index)] == "="
                index = text.index(after: index)
                // An apostrophe with no partner is a letter, not a quote.
                if opensWord, let quote = closingQuotes[character], let close = text[index...].firstIndex(of: quote) {
                    index = text.index(after: close)
                }
            }
            tokens.append(text[start..<index])
        }
        return tokens
    }

    /// What a command leaves in the text: `marker` and the files it writes.
    private static func replacement(for command: String) -> String {
        var written = ""
        var searchStart = command.startIndex
        while let write = command.range(
            of: writePattern, options: .regularExpression, range: searchStart..<command.endIndex
        ) {
            if command[write].contains(".") { written += " " + command[write] }
            searchStart = write.upperBound
        }
        return marker + written
    }

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    // MARK: - Vocabulary

    private static let runVerbs = #"run|runs|running|re-?run|execut(?:e|es|ing)|launch|invoke|ejecut(?:a|ar|e)"#

    /// A program that only reads, with a path: a command wherever it stands.
    private static let readsPathPattern = #"(?<!\S)(?=(?:cat|head|tail|grep|wc|ls)\s+(?:-\S+\s+)*[~./])"#

    private static let hintPattern =
        "(?i)`|\\b(?:\(runVerbs)|commands?|comandos?|show\\s+me|outputs?\\s+of)\\b|\(readsPathPattern)"

    private static let introductionExpression: NSRegularExpression? = {
        let article = #"(?:(?:the|this|these|my|exactly|only|el|este|estos)\s+)?"#
        let noun = #"(?:(?:following|shell|terminal)\s+)?(?:(?:commands?|scripts?|comandos?)\s+)?"#
        let pattern = "(?i)(?:\\b(?:\(runVerbs)|outputs?\\s+of)\\s+\(article)\(noun)|:\\s+|\(readsPathPattern))"
        return try? NSRegularExpression(pattern: pattern)
    }()

    private static let introductionEndPattern =
        "(?i)\\b(?:\(runVerbs)|outputs?\\s+of|commands?|scripts?|comandos?)\\s*:?\\s*$"

    private static let creationVerbs = "write|create|creat|cerate|crefate|build|buid|make|generate|save|produce"
    private static let creationPattern = "(?i)\\b(?:\(creationVerbs))\\b"

    /// A command that names a source file: "analysis.py", "uv run analysis.py".
    private static let scriptCommandPattern =
        #"^[^;|&]*?\w\.(?:py|js|mjs|cjs|jsx|ts|tsx|rb|pl|sh|swift|go|rs|java|kt)\b"#

    private static let namePattern: String = {
        let label = #"(?:as|named|called|in|into|to|files?|file\s?names?)"#
        let creation = #"(?:\#(creationVerbs))(?:\s+(?:an?|the|new))*"#
        return "(?i)\\b(?:\(label)|\(creation))\\s*:?\\s*$"
    }()

    /// "Run this", "show me its output", "command two", with nothing after it
    /// that asks for a file: "run the tests and create:" introduces files.
    private static let commandIntroductionPattern: String = {
        let asksForFile = "\(creationVerbs)|deliverables?"
        return "(?i)\\b(?:\(runVerbs)|commands?|comandos?|show\\s+me|outputs?\\s+of)\\b(?:(?!\\b(?:\(asksForFile))\\b)[^.;])*$"
    }()

    private static let assignmentPattern = #"^[A-Z_][A-Z0-9_]*="#
    private static let scriptPattern = #"(?i)\.(?:py|sh|bash|zsh|rb|js|mjs|cjs|ts|pl|swift|go)$"#

    private static let readPathPattern: String = {
        let path = #"[`"']?~?/[^\s`"',;]*[^\s`"',;.:!?)][`"']?"#
        // An instruction to read, or a program "that reads" the path. In "the
        // file the server reads /srv/config.json" the path is the file to make,
        // and so may be the scripts a web page "loads".
        let reads = #"(?<=^|[-,.;:]\s|\b(?:and|then|please|first|that|which)\s)(?:reads?|parses?|load)(?:\s+from)?|(?:read|load|pars)ing(?:\s+from)?"#
        let from = #"(?<!\b(?:reads?|loads?|loaded|open|opened|served|readable)\s)from"#
        let contents = #"(?<!\b(?:write|create|generate|produce|make)\s(?:the\s)?(?:new\s)?)contents?\s+of"#
        let article = #"(?:(?:the|both)\s+)?(?:files?\s+)?"#
        return "(?i)\\b(\(reads)|\(from)|\(contents))\\s+\(article)\(path)(?:(?:\\s*,\\s*(?:and\\s+)?|\\s+and\\s+)\(path))*"
    }()

    /// Redirections, `tee`, `-o`/`--output`, and commands that write their arguments.
    private static let writePattern: String = {
        let path = #"(?:"[^"]*"|'[^']*'|[^\s;|&<>"']+)"#
        let option = #"(?<!\S)(?:-o|-O|--out(?:put)?(?:[-_](?:file|path))?|--outfile)(?:\s+|=)"#
        let program = #"(?:^|(?<=[;&|\s]))(?:touch|cp|mv|rsync|make)\s[^;|&]+"#
        return ">>?\\s*\(path)|\\btee\\s+(?:-a\\s+)?\(path)(?:\\s+\(path))*|\(option)\(path)|\(program)"
    }()

    private static let closingQuotes: [Character: Character] = ["\"": "\"", "'": "'", "“": "”", "‘": "’"]
    private static let shellLanguages: Set<String> = ["bash", "sh", "zsh", "shell", "console", "terminal"]
    private static let shellJoiners: Set<String> = ["&&", "||", "|", "&", "\\"]

    private static let describedFileNouns: Set<String> = [
        "script", "scripts", "file", "files", "module", "program", "notebook", "package", "code", "project"
    ]

    private static let proseWords: Set<String> = [
        "and", "then", "to", "so", "which", "that", "it", "with", "for", "as", "into", "in", "on", "using", "but",
        "or", "when", "if", "until", "after", "before", "while", "because", "the", "a", "an", "my", "your",
        "called", "named", "titled", "should", "must", "under", "at", "inside"
    ]

    /// Programs whose names are also words an instruction can start with.
    private static let everydayVerbs: Set<String> = [
        "make", "find", "sort", "cut", "test", "time", "file", "go", "more", "less", "touch", "watch", "join", "split",
        "source", "date"
    ]

    private static let programs: Set<String> = everydayVerbs.union([
        "cat", "head", "tail", "grep", "egrep", "rg", "ag", "sed", "awk", "ls", "wc", "diff", "cmp", "uniq", "tr",
        "jq", "yq", "stat", "md5", "md5sum", "shasum", "sha256sum", "echo", "printf", "pwd", "uname", "whoami",
        "cd", "mkdir", "rm", "cp", "mv", "rsync", "tar", "zip", "unzip", "gzip", "gunzip", "xargs", "env", "sudo", "tee",
        "python", "python3", "pip", "pip3", "uv", "uvx", "pytest", "node", "npm", "npx", "yarn", "pnpm", "ruby", "perl",
        "Rscript", "java", "javac", "cargo", "rustc", "swift", "swiftc", "xcodebuild", "bash", "sh", "zsh",
        "docker", "podman", "kubectl", "helm", "terraform", "git", "gh", "gcloud", "bq", "gsutil", "aws", "az", "dbt",
        "psql", "mysql", "sqlite3", "duckdb", "curl", "wget", "ssh", "scp", "pandoc", "cmake", "ninja", "gradle", "mvn",
        "eslint", "prettier", "tsc", "jest", "ruff", "mypy", "black"
    ])
}
