import Foundation

/// Text a request gives to be typed into a field of a page or an app:
/// `write "South is missing files" in the Note field`. Its words describe
/// nothing to deliver, so they go before the request is read for files.
///
/// Only the quoted words go. Everything around them still counts, and wording
/// outside this small grammar is read as before: taking a real request for a
/// file away is worse than asking for one too many.
enum DeliverableTypedText {
    /// Between "in the" and "field" stands the field's name. One of these words
    /// starts something else: `write "config.json" in the repo and add a field`.
    private static let joining = "(?:and|or|then|with|without|to|for|from|of|as|in|into|on|next|beside|near|that|which|whose|folder|directory|file)"
    private static let typed = try? NSRegularExpression(
        pattern: #"(\b(?:write|type|enter|put|insert|paste)\s+)(?:"[^"\n]*"|“[^”\n]*”|'[^'\n]*'|‘[^’\n]*’)"#
            + #"(?=\s+(?:in|into|on|inside)\s+(?:(?:the|this|that|its|a|an)\s+)?(?:(?!\#(joining)\b)[^\s.,;:!?]+\s+){0,4}?"#
            + #"(?:field|text\s?box|(?:search|input|comment|message)\s+(?:box|bar))\b(?!\s+(?:folder|directory)))"#,
        options: .caseInsensitive
    )

    static func removing(from text: String) -> String {
        guard let typed else { return text }
        return typed.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: #"$1"""#
        )
    }

    /// Nothing when the title is only the start of the goal: the goal says the
    /// same, and a title cut in the middle of a quotation says something else.
    static func title(_ title: String, besides goal: String) -> String {
        let start = (title.hasSuffix("...") ? String(title.dropLast(3)) : title).trimmingCharacters(in: .whitespacesAndNewlines)
        let text = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        return !start.isEmpty && text.hasPrefix(start) ? "" : title
    }
}
