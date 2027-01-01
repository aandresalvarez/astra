import Foundation

/// How the shelf reads and compares the addresses of its pages.
enum WorkspacePageAddress {
    /// In the toolbar while nobody writes there. `https` is what a page has, so
    /// only another scheme says something. A file has its name: the way to it is
    /// long and is in the help of its tab.
    static func text(for address: String) -> String {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isBlank(address) else { return "" }
        guard let url = URL(string: address) else { return address }
        if url.isFileURL { return url.lastPathComponent }
        let secure = "https://"
        guard address.lowercased().hasPrefix(secure) else { return address }
        let text = String(address.dropFirst(secure.count))
        let isFirstPage = url.path() == "/" && url.query() == nil && url.fragment() == nil
        return isFirstPage && text.hasSuffix("/") ? String(text.dropLast()) : text
    }

    /// The whole address, for the help of a tab.
    static func help(for address: String) -> String {
        guard let url = URL(string: address), url.isFileURL else { return address }
        return (url.path as NSString).abbreviatingWithTildeInPath
    }

    /// Whether a page with `address` already shows `target`. The host does not
    /// care about upper case, and an address without a path is its first page.
    static func isSame(_ address: String, _ target: URL) -> Bool {
        guard !isBlank(address), let url = URL(string: address) else { return false }
        if url.isFileURL || target.isFileURL {
            return url.isFileURL && target.isFileURL
                && url.standardizedFileURL.path == target.standardizedFileURL.path
        }
        return comparable(url) == comparable(target)
    }

    static func isBlank(_ address: String) -> Bool {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return address.isEmpty || address == "about:blank"
    }

    private static func comparable(_ url: URL) -> URLComponents? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
        parts.scheme = parts.scheme?.lowercased()
        parts.host = parts.host?.lowercased()
        if parts.path.isEmpty { parts.path = "/" }
        return parts
    }
}
