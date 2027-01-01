import CryptoKit
import Foundation

/// Stands for one change of a page: everything that the page is asked to do.
///
/// ASTRA makes it from the words of the command that the person approved, and
/// the page from the request that reaches it. The one who calls says nothing
/// about what was approved, so it cannot use an approval for something else.
public enum BrowserChangeKey {
    /// Nil when the words make no request, or when it depends on a file: its
    /// text can be another one when the command runs, and the person did not
    /// read it.
    public static func key(of words: [String]) -> String? {
        guard let request = try? BrowserToolRequest.make(for: words, readFile: { _ in nil }) else { return nil }
        return key(
            method: request.method, path: request.path,
            hasQuery: !request.queryItems.isEmpty, body: request.body ?? Data()
        )
    }

    /// The bytes of the body count, not what one reader of JSON makes of them:
    /// another one can read the same text differently. No change has a query.
    public static func key(method: String, path: String, hasQuery: Bool, body: Data) -> String {
        digest([Data(method.utf8), Data(path.utf8), Data((hasQuery ? "query" : "").utf8), body])
    }

    /// One short text for several parts. Their lengths count, so no sign in a
    /// part can end it.
    public static func digest(_ parts: [Data]) -> String {
        var hash = SHA256()
        for part in parts {
            hash.update(data: Data("\(part.count):".utf8))
            hash.update(data: part)
        }
        return hash.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
