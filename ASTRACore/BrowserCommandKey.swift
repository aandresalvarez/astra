import CryptoKit
import Foundation

/// Names one `astra-browser` command with all its words, so that the page can
/// tell a change that the person approved from any other.
///
/// Every sign of a word counts, and so does where a word ends: `#Review` is
/// another button than `#review`, and the text "Cancel --selector #pay" is not
/// the option `--selector`. Who reads the words from the text of a shell has to
/// give them as the shell does.
public enum BrowserCommandKey {
    /// `astra-browser` sends the key of its command in this header.
    public static let header = "X-ASTRA-Browser-Command"

    /// The words after `astra-browser`.
    public static func key(of words: [String]) -> String {
        var hash = SHA256()
        for word in words {
            // The length comes first, so no sign in a word can end it.
            hash.update(data: Data("\(word.utf8.count):".utf8))
            hash.update(data: Data(word.utf8))
        }
        return hash.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
