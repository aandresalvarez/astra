import Foundation
import SwiftData

/// Which tab a file opens in, from the tree or from the field of "New tab". What
/// a task made opens where `ContentView.openGeneratedFile` says instead: there
/// the person wants to see the result, and not to look for a file.
enum WorkspaceShelfFileRule {
    enum Target: Equatable {
        case document
        case browser
    }

    static func isPage(_ path: String) -> Bool { ShelfArtifactRouter.shelfID(for: path) == .browser }

    /// An HTML file gets a page of its own, so it never takes the place of what
    /// the person has in another one. Where the browser is off it opens as text.
    static func target(for path: String, canUseBrowser: Bool) -> Target {
        isPage(path) && canUseBrowser ? .browser : .document
    }
}

/// Which task the Query tab is about, and what it does when ASTRA learns more
/// about the query of that task. That happens after each write to the task, so
/// it must never take away what the person writes.
struct WorkspaceShelfQuery: Equatable {
    enum Step: Equatable {
        case stay
        case select(String)
        /// A blank query that is there already, or a new one.
        case openBlank(String?)
        case load(String)
    }

    private(set) var taskID: PersistentIdentifier?
    /// The blank query that stands for a task whose file is not there yet.
    private var blankID: String?

    mutating func show(_ taskID: PersistentIdentifier, blankID: String? = nil) {
        self.taskID = taskID
        self.blankID = blankID
    }

    func step(
        for task: PersistentIdentifier, path: String, documents: [ShelfQueryDocument], selectedID: String?
    ) -> Step {
        func isBlank(_ document: ShelfQueryDocument) -> Bool { document.sourcePath == nil && document.sql.isEmpty }
        if taskID == task {
            // Only the blank query that waited for the file makes room for it.
            guard !path.isEmpty, let blankID, selectedID == blankID,
                  documents.contains(where: { $0.id == blankID && isBlank($0) }) else { return .stay }
        }
        if path.isEmpty { return .openBlank(documents.first(where: isBlank)?.id) }
        // Reading the file again would drop the text that is not saved.
        if let open = documents.first(where: { $0.sourcePath == path }), open.isDirty { return .select(open.id) }
        return .load(path)
    }
}

extension ShelfAvailabilityPolicy {
    /// Whether the workspace turned this kind of shelf off. A kind that only
    /// waits for a task, or for the plan of one, is not off.
    func isOff(_ item: WorkspaceCanvasItem) -> Bool {
        !canPresent(item.shelfID, in: Context(
            hasShelf: true, hasPlanContent: true, hasQueryShelfContent: true,
            isComposingWorkspaceApp: true, activeShelfID: nil
        ))
    }
}

/// What Return does in the field of "New tab". Files come before a guess, and
/// the web comes last.
enum WorkspaceShelfStartPick: Equatable {
    case openAddress(String)
    case openFile(URL)
    case searchWeb(String)

    /// Nil while a file can still turn up, and when there is nothing to open.
    init?(_ text: String, firstFile: URL?, isSearching: Bool, canUseBrowser: Bool) {
        let address = canUseBrowser ? WorkspaceShelfAddress(text) : .none
        if case .certain(let address) = address {
            self = .openAddress(address)
        } else if let firstFile {
            self = .openFile(firstFile)
        } else if isSearching {
            return nil
        } else if let address = address.address {
            self = .openAddress(address)
        } else if canUseBrowser, let words = WorkspaceShelfAddress.webSearch(for: text) {
            self = .searchWeb(words)
        } else {
            return nil
        }
    }
}

/// What the text in the field of "New tab" can be.
enum WorkspaceShelfAddress: Equatable {
    case none
    /// Return opens it in the browser.
    case certain(String)
    /// It reads like the name of a file, and like an address too: `notes.md`.
    /// The files come first, and without one the address is offered.
    case possible(String)

    var address: String? {
        switch self {
        case .none: nil
        case .certain(let address), .possible(let address): address
        }
    }

    init(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self = Self.read(text)
    }

    /// What to look for on the web. Nil for an address, a path and the name of
    /// a file.
    static func webSearch(for text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, read(text) == .none, !text.hasPrefix("/"), !text.hasPrefix("~/") else { return nil }
        if text.contains(where: \.isWhitespace) { return text }
        return text.hasPrefix(".") || text.contains("://") || isFileName(text) ? nil : text
    }

    private static func read(_ text: String) -> WorkspaceShelfAddress {
        guard !text.isEmpty, !text.contains(where: \.isWhitespace) else { return .none }
        let lowered = text.lowercased()
        if ["http://", "https://"].contains(where: { lowered.hasPrefix($0) && lowered.count > $0.count }) {
            return .certain(text)
        }
        guard !text.contains("://"), !text.hasPrefix("/"), !text.hasPrefix("~"), !text.hasPrefix(".") else { return .none }

        let authority = text.prefix { !"/?#".contains($0) }
        let rest = text.dropFirst(authority.count)
        let parts = authority.split(separator: ":", omittingEmptySubsequences: false)
        guard let host = parts.first?.lowercased(), !host.isEmpty, parts.count <= 2 else { return .none }
        let port = parts.count == 2 ? Int(parts[1]) : nil
        guard parts.count == 1 || port.map({ (1...65_535).contains($0) }) == true else { return .none }

        // A server on this Mac has no certificate, and the browser would try https.
        if host == "localhost" || isIPv4(host) { return .certain("http://\(text)") }
        guard isHostName(host) else { return .none }
        let labels = host.split(separator: ".")
        guard labels.count > 1 else { return port == nil ? .none : .certain("http://\(text)") }
        guard labels.last!.allSatisfy(\.isLetter), labels.last!.count > 1 else { return .none }
        let isPlainName = rest.isEmpty && port == nil && labels.first != "www"
        return isPlainName && isFileName(host) ? .possible(text) : .certain(text)
    }

    private static func isIPv4(_ host: String) -> Bool {
        let numbers = host.split(separator: ".", omittingEmptySubsequences: false)
        return numbers.count == 4 && numbers.allSatisfy { UInt8($0) != nil }
    }

    private static func isHostName(_ host: String) -> Bool {
        host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            !label.isEmpty && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.allSatisfy { $0 == "-" || ($0.isASCII && ($0.isLetter || $0.isNumber)) }
        }
    }

    private static func isFileName(_ name: String) -> Bool {
        ShelfArtifactRouter.shelfID(for: name) != nil
            || otherExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    /// Files that the shelf has no viewer of its own for.
    private static let otherExtensions: Set<String> = [
        "pdf", "png", "jpg", "jpeg", "gif", "svg", "webp", "heic", "docx", "xlsx", "pptx", "zip", "gz", "ipynb", "rmd",
        "parquet", "sqlite", "db", "mp4", "mov"
    ]
}
