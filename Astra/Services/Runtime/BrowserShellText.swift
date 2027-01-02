import Foundation

/// The text that an `astra-browser` command writes, when the command comes
/// through a shell.
///
/// The checks of shell commands cut a command at each `;` and each new line, also
/// inside quotes: that is how they find a command in the text of another one.
/// But a note with a `;` was then half a command, and nobody could approve it.
enum BrowserShellText {
    private static let semicolon: Character = "\u{F8FE}"

    /// Only for the quoted words of `astra-browser`. A text in which the shell
    /// runs something stays as it is, and so do all other commands.
    static func hidingSeparators(in command: String) -> String {
        guard command.contains(BrowserBridgeMCPProjection.toolCommand) else { return command }
        var result = "", segment = "", text = ""
        var quote: Character?
        var isEscaped = false
        func close(_ text: String, in quote: Character) -> String {
            let runsSomething = quote == "\"" && (text.contains("$(") || text.contains("`"))
            guard isBrowser(segment), !runsSomething else { return text }
            return String(text.map { $0 == ";" ? semicolon : $0.isNewline ? " " : $0 })
        }
        for character in command {
            if let open = quote {
                if character == open, !isEscaped {
                    result += close(text, in: open) + String(open)
                    segment += "_"
                    (quote, text) = (nil, "")
                } else {
                    text.append(character)
                    isEscaped = character == "\\" && open == "\"" && !isEscaped
                }
                continue
            }
            result.append(character)
            if isEscaped {
                isEscaped = false
                segment.append(character)
            } else if character == "\\" {
                isEscaped = true
            } else if character == "'" || character == "\"" {
                quote = character
            } else if ";|&()".contains(character) || character.isNewline {
                segment = ""
            } else {
                segment.append(character)
            }
        }
        return result + text
    }

    static func restored(_ command: String) -> String {
        String(command.map { $0 == semicolon ? ";" : $0 })
    }

    /// The commands of a shell text that does nothing but use the page, each as
    /// its words, or nil.
    ///
    /// It does not read shells, it knows one plain form: `astra-browser` by its
    /// name alone, bare words of signs that mean nothing to a shell, text in
    /// quotes in which the shell fills in nothing, and `&&`, `;` or a new line
    /// between two commands. Any other sign could do more than the words say.
    static func pageCommands(in text: String) -> [[String]]? {
        let signs = Array(text.unicodeScalars)
        var commands: [[String]] = [[]]
        var word: String?
        var index = 0
        func endWord() {
            if let word { commands[commands.count - 1].append(word) }
            word = nil
        }
        func endCommand() {
            endWord()
            commands.append([])
        }
        while index < signs.count {
            if word == nil, let length = harmlessRedirection(in: signs, at: index) {
                index += length
                continue
            }
            let sign = signs[index]
            index += 1
            switch sign {
            case " ", "\t": endWord()
            case ";", "\n": endCommand()
            case "&":
                guard index < signs.count, signs[index] == "&" else { return nil }
                index += 1
                endCommand()
            case "'", "\"":
                var quoted = String.UnicodeScalarView()
                while index < signs.count, signs[index] != sign {
                    if sign == "\"" {
                        if "$`".unicodeScalars.contains(signs[index]) { return nil }
                        if signs[index] == "\\" {
                            index += 1
                            guard index < signs.count, "\"\\$`".unicodeScalars.contains(signs[index]) else { return nil }
                        }
                    }
                    quoted.append(signs[index])
                    index += 1
                }
                guard index < signs.count else { return nil }
                index += 1
                word = (word ?? "") + String(quoted)
            // `'it'\''s late'`
            case "\\" where index < signs.count && "'\"".unicodeScalars.contains(signs[index]):
                word = (word ?? "") + String(signs[index])
                index += 1
            // zsh puts the path of a program in the place of `=name`.
            case "=" where (word ?? "").isEmpty: return nil
            case _ where bareSigns.contains(sign): word = (word ?? "") + String(sign)
            default: return nil
            }
        }
        endWord()
        commands.removeAll(where: \.isEmpty)
        guard !commands.isEmpty, commands.allSatisfy({ $0.first == BrowserBridgeMCPProjection.toolCommand }) else { return nil }
        return commands
    }

    /// The same, for a text that only reads or opens pages.
    static func pageReads(in text: String) -> [[String]]? {
        pageCommands(in: text).flatMap { commands in
            commands.allSatisfy { $0.count == 1 || !ShelfBrowserBridgeCommandRouter.commandChangesPage($0[1]) } ? commands : nil
        }
    }

    /// The words that each `astra-browser` of a shell text gets, sign by sign.
    ///
    /// For the page, which compares them with what reaches it. So it leaves out a
    /// command in which the shell fills something in: nobody knows its words
    /// before it runs. It says nothing about what else the text does.
    static func exactCommands(in text: String) -> [[String]] {
        var reader = ExactReader(signs: Array(text.unicodeScalars))
        reader.read(until: nil)
        return reader.commands
    }

    /// The command of the browser tool, whose words are in quotes as they are.
    /// It is one command: with more in it, nobody could tell which one is meant.
    static func toolWords(in command: String) -> [String] {
        let commands = exactCommands(in: command)
        return commands.count == 1 ? commands[0] : RuntimeSandboxDenialDiagnostics.shellWords(in: command)
    }

    /// What is left of some words in the checks of shell commands, which change
    /// capital letters, spaces and quotes.
    static func rough(_ words: some Sequence<String>) -> [String] {
        words.map { word in
            word.lowercased().filter { !"'\"\\".contains($0) }.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
    }

    private static let bareSigns = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./:@%+,=".unicodeScalars)

    /// Agents like to add these: they write no file.
    private static func harmlessRedirection(in signs: [Unicode.Scalar], at index: Int) -> Int? {
        ["2>&1", "2>/dev/null", "2> /dev/null", ">/dev/null", "> /dev/null"].first { form in
            let end = index + form.unicodeScalars.count
            return signs[index...].starts(with: form.unicodeScalars) && (end == signs.count || " \t\n;&".unicodeScalars.contains(signs[end]))
        }?.unicodeScalars.count
    }

    private static func isBrowser(_ segment: String) -> Bool {
        let name = segment.split(whereSeparator: \.isWhitespace).first { !$0.contains("=") }
        return name?.split(separator: "/").last.map(String.init) == BrowserBridgeMCPProjection.toolCommand
    }
}

/// Reads a shell text for `BrowserShellText.exactCommands`. It follows quotes,
/// and what runs inside another command, only to know where each word ends.
private struct ExactReader {
    let signs: [Unicode.Scalar]
    private(set) var commands: [[String]] = []
    private var index = 0

    init(signs: [Unicode.Scalar]) { self.signs = signs }

    private struct Word {
        var text = ""
        /// The shell fills in nothing.
        var isExact = true
    }

    /// What can stand before the name of a program.
    private static let leadingWords: Set = [
        "env", "if", "then", "do", "else", "elif", "while", "until", "time", "command", "builtin", "exec", "!"
    ]
    /// A `$` before one of these is only a `$`, in bash and in zsh.
    private static let afterPlainDollar = Set(" \t\n.,;:|/)%&<>]\\".unicodeScalars)
    private static let afterPlainDollarInQuotes = afterPlainDollar.union("'}\"".unicodeScalars)
    private static let digits = Set("0123456789".unicodeScalars)

    mutating func read(until end: Unicode.Scalar?) {
        var words: [Word] = []
        var word = Word()
        var hasWord = false, isFile = false
        func endWord() {
            guard hasWord else { return }
            if !isFile { words.append(word) }
            (word, hasWord, isFile) = (Word(), false, false)
        }
        func endCommand(in reader: inout ExactReader) {
            endWord()
            reader.add(words)
            (words, isFile) = ([], false)
        }
        while index < signs.count {
            let sign = signs[index]
            index += 1
            if sign == end { break }
            switch sign {
            case " ", "\t": endWord()
            case "#" where !hasWord:
                while index < signs.count, signs[index] != "\n" { index += 1 }
            case "'":
                hasWord = true
                guard let close = signs[index...].firstIndex(of: "'") else { return index = signs.count }
                word.text.unicodeScalars.append(contentsOf: signs[index..<close])
                index = close + 1
            case "\"":
                hasWord = true
                guard readQuoted(into: &word) else { return }
            case "\\":
                if index < signs.count, signs[index] == "\n" {
                    index += 1
                } else {
                    hasWord = true
                    word.text.unicodeScalars.append(peek ?? sign)
                    index += 1
                }
            case "$", "`":
                hasWord = true
                if sign == "$", peek.map(Self.afterPlainDollar.contains) ?? true {
                    word.text.unicodeScalars.append(sign)
                } else {
                    word.isExact = false
                    readFilledIn(after: sign)
                }
            case "<", ">",
                 "&" where peek == ">":
                // `2>&1`, `> file`: neither the number nor the file is a word.
                if sign != "&", hasWord, word.text.unicodeScalars.allSatisfy(Self.digits.contains), Self.digits.contains(signs[index - 2]) {
                    (word, hasWord) = (Word(), false)
                }
                endWord()
                while let next = peek, "<>&|".unicodeScalars.contains(next) { index += 1 }
                // `<(date)` is a word, and the shell makes it up.
                if peek == "(" { words.append(Word(isExact: false)) } else { isFile = true }
            case "(":
                endCommand(in: &self)
                read(until: ")")
            case ";", "\n", "|", "&", ")": endCommand(in: &self)
            default:
                hasWord = true
                word.text.unicodeScalars.append(sign)
            }
        }
        endCommand(in: &self)
    }

    private var peek: Unicode.Scalar? { index < signs.count ? signs[index] : nil }

    /// The text after a `"`, to its end. False when it has none.
    private mutating func readQuoted(into word: inout Word) -> Bool {
        while let sign = peek {
            index += 1
            switch sign {
            case "\"": return true
            case "\\":
                guard let next = peek, "\"\\$`\n".unicodeScalars.contains(next) else {
                    word.text.unicodeScalars.append(sign)
                    continue
                }
                index += 1
                if next != "\n" { word.text.unicodeScalars.append(next) }
            case "$" where peek.map(Self.afterPlainDollarInQuotes.contains) ?? true:
                word.text.unicodeScalars.append(sign)
            case "$", "`":
                word.isExact = false
                readFilledIn(after: sign)
            default: word.text.unicodeScalars.append(sign)
            }
        }
        return false
    }

    /// What the shell runs or works out in the place of a part of a word.
    private mutating func readFilledIn(after sign: Unicode.Scalar) {
        switch sign == "`" ? sign : peek {
        case "`":
            // The shell reads this text twice, and the first time takes a `\` away.
            var inner: [Unicode.Scalar] = []
            while let next = peek, next != "`" {
                index += 1
                if next == "\\", let escaped = peek, "\\$`".unicodeScalars.contains(escaped) {
                    inner.append(escaped)
                    index += 1
                } else {
                    inner.append(next)
                }
            }
            index += 1
            var reader = ExactReader(signs: inner)
            reader.read(until: nil)
            commands += reader.commands
        case "(":
            index += 1
            read(until: ")")
        case "'":
            index += 1
            while let next = peek, next != "'" { index += next == "\\" ? 2 : 1 }
            index += 1
        default: break
        }
    }

    private mutating func add(_ words: [Word]) {
        let command = words.drop { Self.leadingWords.contains($0.text) || ($0.text.contains("=") && !$0.text.hasPrefix("-")) }
        let arguments = command.dropFirst()
        guard command.first?.text.split(separator: "/").last.map(String.init) == BrowserBridgeMCPProjection.toolCommand,
              arguments.allSatisfy(\.isExact) else { return }
        commands.append([BrowserBridgeMCPProjection.toolCommand] + arguments.map(\.text))
    }
}
