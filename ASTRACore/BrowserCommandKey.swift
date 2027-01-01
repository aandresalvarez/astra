import CryptoKit
import Foundation

/// Names one `astra-browser` command with all its words, so that the page can
/// tell a change that the person approved from any other.
///
/// The same command arrives in several ways: as the list of words of a tool, as
/// text in a shell with quotes of its own, or as what the shell made of it. So
/// quotes, spacing and capital letters do not count. Where a word ends does:
/// the text "Cancel --selector #pay" is not the option `--selector`.
public enum BrowserCommandKey {
    /// `astra-browser` sends the key of its command in this header.
    public static let header = "X-ASTRA-Browser-Command"

    /// The words after `astra-browser`.
    public static func key(of words: [String]) -> String {
        let plain = words.map { word in
            word.lowercased().filter { !"'\"\\".contains($0) }.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }.joined(separator: "\u{1F}")
        return SHA256.hash(data: Data(plain.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
