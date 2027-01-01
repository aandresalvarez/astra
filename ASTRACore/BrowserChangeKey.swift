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
            query: Dictionary(request.queryItems.map { ($0.name, $0.value ?? "") }) { $1 }, body: request.body ?? Data()
        )
    }

    /// The bytes of the body count, not what one reader of JSON makes of them:
    /// another one can read the same text differently.
    public static func key(method: String, path: String, query: [String: String], body: Data) -> String {
        digest([Data(method.utf8), Data(path.utf8), body]
            + query.sorted { $0.key < $1.key }.flatMap { [Data($0.key.utf8), Data($0.value.utf8)] })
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
