import Foundation
import ASTRAPersistence

/// A file that a search found.
struct WorkspaceFileHit: Identifiable, Equatable, Sendable {
    let url: URL
    let name: String
    /// The workspace folder it is in, and the way down from there.
    let folder: String
    let symbolName: String

    var id: String { url.path }
}

/// Finds files by name. A pure function of the index, for any actor.
enum WorkspaceFileSearch {
    struct Result: Equatable, Sendable {
        var hits: [WorkspaceFileHit] = []
        var hasMore = false
    }

    /// How many files the index read before it stopped at its limit. Nil when it
    /// has all of them.
    static func partialCount(of snapshot: WorkspaceFileIndexSnapshot) -> Int? {
        snapshot.isTruncated ? snapshot.nodes.lazy.filter { !$0.isDirectory }.count : nil
    }

    /// A file that was not read can still be there, so this never says more than
    /// what was read.
    static func nothingFound(partialCount: Int?) -> String {
        partialCount.map { "Not found in the first \($0.formatted()) files." } ?? "No files match."
    }

    /// The words of a search, in lower case.
    static func words(in text: String) -> [String] {
        text.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// Best matches first. Every word has to match; the name counts before the
    /// folder, and an exact name before the start of one. Only the way down
    /// from the workspace folder counts, never the path above it: the person's
    /// own user name would match every file.
    static func result(
        for words: [String],
        in nodes: [WorkspaceFileNode],
        roots: [WorkspaceFileRoot],
        limit: Int
    ) -> Result {
        guard !words.isEmpty else { return Result() }
        let order = Dictionary(roots.enumerated().map { ($0.element.id, $0.offset) }) { first, _ in first }
        var matches: [(node: WorkspaceFileNode, rank: Int)] = []
        for (index, node) in nodes.enumerated() where !node.isDirectory {
            if index % 512 == 0, Task.isCancelled { return Result() }
            if let rank = rank(of: node, for: words) { matches.append((node, rank)) }
        }
        matches.sort { first, second in
            if first.rank != second.rank { return first.rank < second.rank }
            if first.node.depth != second.node.depth { return first.node.depth < second.node.depth }
            if first.node.name.count != second.node.name.count {
                return first.node.name.count < second.node.name.count
            }
            let firstRoot = order[first.node.rootID] ?? .max, secondRoot = order[second.node.rootID] ?? .max
            if firstRoot != secondRoot { return firstRoot < secondRoot }
            return first.node.relativePath.localizedStandardCompare(second.node.relativePath) == .orderedAscending
        }

        let titles = Dictionary(roots.map { ($0.id, $0.title) }) { first, _ in first }
        // A folder inside another one of the workspace lists its files twice.
        var seen: Set<String> = []
        var result = Result()
        for match in matches where seen.insert(match.node.path).inserted {
            guard result.hits.count < limit else {
                result.hasMore = true
                break
            }
            result.hits.append(hit(match.node, rootTitle: titles[match.node.rootID] ?? ""))
        }
        return result
    }

    /// Lower is better. Nil when a word is nowhere.
    static func rank(of node: WorkspaceFileNode, for words: [String]) -> Int? {
        let name = node.name.lowercased()
        var folder: String?
        var total = 0
        for word in words {
            if name == word || (name as NSString).deletingPathExtension == word {
                continue
            } else if name.hasPrefix(word) {
                total += 1
            } else if startsWord(word, in: name) {
                total += 2
            } else if name.contains(word) {
                total += 3
            } else {
                let path = folder ?? node.relativePath.lowercased()
                folder = path
                guard path.contains(word) else { return nil }
                total += 8
            }
        }
        return total
    }

    /// Whether `word` starts a part of a name, as "counts" does in "row-counts".
    private static func startsWord(_ word: String, in name: String) -> Bool {
        var start = name.startIndex
        while let range = name.range(of: word, range: start..<name.endIndex) {
            if range.lowerBound > name.startIndex {
                let before = name[name.index(before: range.lowerBound)]
                if !before.isLetter, !before.isNumber { return true }
            }
            start = name.index(after: range.lowerBound)
        }
        return false
    }

    private static func hit(_ node: WorkspaceFileNode, rootTitle: String) -> WorkspaceFileHit {
        WorkspaceFileHit(
            url: URL(fileURLWithPath: node.path),
            name: node.name,
            folder: WorkspaceFilesPlaces.folderLabel(root: rootTitle, relativePath: node.parentRelativePath),
            symbolName: WorkspaceFilesTree.symbolName(for: node.path)
        )
    }
}
