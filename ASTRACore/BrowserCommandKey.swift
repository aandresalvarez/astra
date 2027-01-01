import CryptoKit
import Foundation

/// Names one `astra-browser` command with all its words, so that the page can
/// tell a change that the person approved from any other.
///
/// The same command arrives in several ways: as the list of words of a tool, as
/// text in a shell with quotes of its own, or as what the shell made of it. So
/// quotes, spacing and capital letters do not count.
public enum BrowserCommandKey {
    /// `astra-browser` sends the key of its command in this header.
    public static let header = "X-ASTRA-Browser-Command"

    /// The words after `astra-browser`.
    public static func key(of words: [String]) -> String { key(of: words.joined(separator: " ")) }

    public static func key(of text: String) -> String {
        let plain = text.lowercased().filter { !"'\"\\".contains($0) }
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return SHA256.hash(data: Data(plain.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
