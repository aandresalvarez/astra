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
