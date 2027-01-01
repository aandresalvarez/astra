import Foundation
import ASTRACore

/// Text that somebody else wrote, made safe to read on a page. It is only for
/// the screen: what is added stays as the file has it.
///
/// A name and a line are cut, so that nothing pushes the warnings away. All that
/// an agent reads and all that runs is shown whole, with a code in the place of
/// each character that nobody can see.
enum CapabilityFileText {
    static let nameLimit = PluginSourceDisplayText.nameLimit
    static let lineLimit = 240
    static let noticeLimit = 400

    /// A name or a line: hidden characters are gone, and it has a limit. Not
    /// `PluginSourceDisplayText.clean`, which takes the joiners out of signs and
    /// scripts that need them.
    static func line(_ text: String, limit: Int) -> String {
        var seen = String.UnicodeScalarView()
        for (scalar, isHidden) in marked(text) where !isHidden { seen.append(scalar) }
        let words = String(seen).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return words.count > limit ? words.prefix(limit - 1).trimmingCharacters(in: .whitespaces) + "…" : words
    }

    /// Whether that line says all of it. The page shows the rest somewhere else.
    static func isWhole(_ text: String, limit: Int) -> Bool {
        line(text, limit: .max).count <= limit && !marked(text).contains { $0.isHidden }
    }

    /// A text with its lines. A long empty stretch is named, because what comes
    /// after it is easy to miss.
    static func whole(_ text: String) -> String {
        var shown = String.UnicodeScalarView()
        var previous: Unicode.Scalar?
        for (scalar, isHidden) in marked(text) {
            if isHidden {
                shown.append(contentsOf: code(scalar).unicodeScalars)
            } else if scalar == "\r" {
                shown.append("\n")
            } else if scalar != "\n" || previous != "\r" {
                shown.append(scalar)
            }
            previous = scalar
        }
        let lines = String(shown).components(separatedBy: "\n").map { namingSpaces(in: $0, over: 40) }
        return namingEmptyLines(in: lines, over: 3).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A command, an address or the name of something that runs: on one line,
    /// and never cut.
    static func command(_ text: String) -> String {
        var shown = String.UnicodeScalarView()
        for (scalar, isHidden) in marked(text) {
            switch scalar {
            case "\n", "\r": shown.append("↵")
            case "\t": shown.append(" ")
            // Another space than the usual one makes another command.
            case _ where isHidden || (scalar.properties.generalCategory == .spaceSeparator && scalar != " "):
                shown.append(contentsOf: code(scalar).unicodeScalars)
            default: shown.append(scalar)
            }
        }
        return namingSpaces(in: String(shown), over: 3).trimmingCharacters(in: .whitespaces)
    }

    /// Whether some text in it has characters that nobody can see.
    static func hidesSomething(in package: PluginPackage) -> Bool {
        guard let data = try? JSONEncoder().encode(package),
              let values = try? JSONSerialization.jsonObject(with: data) else { return false }
        return hidesSomething(in: values)
    }

    private static func hidesSomething(in value: Any) -> Bool {
        switch value {
        case let text as String: marked(text).contains { $0.isHidden }
        case let list as [Any]: list.contains(where: hidesSomething)
        case let fields as [String: Any]: fields.values.contains(where: hidesSomething)
        default: false
        }
    }

    // MARK: Hidden characters

    static func code(_ scalar: Unicode.Scalar) -> String {
        let number = String(scalar.value, radix: 16, uppercase: true)
        return "⟨U+\(String(repeating: "0", count: max(0, 4 - number.count)))\(number)⟩"
    }

    private static func marked(_ text: String) -> [(scalar: Unicode.Scalar, isHidden: Bool)] {
        let scalars = Array(text.unicodeScalars)
        return scalars.indices.map { index in
            let before = index > 0 ? scalars[index - 1] : nil
            let after = index + 1 < scalars.count ? scalars[index + 1] : nil
            return (scalars[index], isHidden(scalars[index], between: before, and: after))
        }
    }

    private static func isHidden(
        _ scalar: Unicode.Scalar, between before: Unicode.Scalar?, and after: Unicode.Scalar?
    ) -> Bool {
        switch scalar.value {
        case 0x09, 0x0A, 0x0D: return false
        // They choose the look of the sign before them.
        case 0xFE0E, 0xFE0F: return before?.properties.isEmoji != true
        // They belong to some scripts, and to signs made of several.
        case 0x200C, 0x200D: return !(canJoin(before) && canJoin(after))
        // An empty braille cell looks like a space.
        case 0x2800: return true
        default: break
        }
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: return true
        default: return scalar.properties.isDefaultIgnorableCodePoint
        }
    }

    private static func canJoin(_ scalar: Unicode.Scalar?) -> Bool {
        guard let scalar, !scalar.isASCII else { return false }
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark: return true
        default: return scalar.properties.isEmoji || scalar.properties.isAlphabetic
        }
    }

    // MARK: Empty stretches

    private static func namingSpaces(in line: String, over limit: Int) -> String {
        var shown = "", spaces = ""
        func close() {
            shown += spaces.count > limit ? " ⟨\(spaces.count) spaces⟩ " : spaces
            spaces = ""
        }
        for character in line {
            if character.isWhitespace { spaces.append(character) } else { close(); shown.append(character) }
        }
        // Spaces at the end of a line hide nothing.
        return shown
    }

    private static func namingEmptyLines(in lines: [String], over limit: Int) -> String {
        var shown: [String] = [], empty = 0
        for line in lines {
            if line.isEmpty { empty += 1; continue }
            shown += empty > limit && !shown.isEmpty ? ["⟨\(empty) empty lines⟩"] : Array(repeating: "", count: empty)
            empty = 0
            shown.append(line)
        }
        return shown.joined(separator: "\n")
    }
}
