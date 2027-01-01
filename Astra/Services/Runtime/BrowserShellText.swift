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

    private static func isBrowser(_ segment: String) -> Bool {
        let name = segment.split(whereSeparator: \.isWhitespace).first { !$0.contains("=") }
        return name?.split(separator: "/").last.map(String.init) == BrowserBridgeMCPProjection.toolCommand
    }
}
