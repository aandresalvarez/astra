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

/// Pure state machine for the address field's display/edit lifecycle. The
/// field shows formatted display text at rest and the raw URL while editing,
/// and an in-progress edit must survive focus changes (a Go click can blur
/// the field before the button action runs). This is too subtle to live inline in
/// the view: every transition is here, exercised directly by unit tests, and the
/// view just forwards events.
struct ShelfBrowserAddressEditModel {
    private(set) var hasPendingEdit = false
    private var focusBaseline: String?
    private var focusBeganWithPendingEdit = false

    mutating func focusGained(text: inout String, currentURL: String) {
        focusBeganWithPendingEdit = hasPendingEdit
        // Swap the at-rest display form for the raw URL — but never clobber
        // a preserved pending edit.
        if !hasPendingEdit,
           text == WorkspacePageAddress.text(for: currentURL) {
            text = currentURL
        }
        focusBaseline = text
    }

    mutating func focusLost(text: inout String, currentURL: String) {
        // "Unchanged since focus began" only means untouched when the focus
        // session STARTED clean; if it started on a pending edit, unchanged
        // text is still that pending edit. Restoring the raw current URL by
        // hand always counts as reverting.
        if text == currentURL || (text == focusBaseline && !focusBeganWithPendingEdit) {
            hasPendingEdit = false
            text = WorkspacePageAddress.text(for: currentURL)
        } else {
            hasPendingEdit = true
        }
        focusBaseline = nil
    }

    mutating func navigationCommitted(text: inout String, currentURL: String) {
        hasPendingEdit = false
        text = WorkspacePageAddress.text(for: currentURL)
    }

    /// Esc: the address of the page is back, as it is while a person edits it.
    /// Losing the focus after this counts as untouched.
    mutating func reverted(text: inout String, currentURL: String) {
        hasPendingEdit = false
        text = currentURL
    }

    /// What Go/Return should load. At-rest display text (e.g. "report.html")
    /// is not a real URL — submitting it would resolve as a web host — so
    /// untouched at-rest state means "go to the current page". Anything the
    /// user actually typed submits verbatim.
    func submissionTarget(text: String, currentURL: String, isFocused: Bool, hasDisplayablePage: Bool) -> String {
        let isAtRestDisplayText = !isFocused
            && !hasPendingEdit
            && hasDisplayablePage
            && text == WorkspacePageAddress.text(for: currentURL)
        return isAtRestDisplayText ? currentURL : text
    }
}
