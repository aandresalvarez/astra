import Foundation
import ASTRACore
import ASTRAPersistence

/// The files of a read, by the directory they are in. Made once per read, away
/// from the main actor; after that an open directory costs only its own rows.
struct WorkspaceFilesContents: Equatable, Sendable {
    static let empty = WorkspaceFilesContents(nodes: [])

    let nodes: [WorkspaceFileNode]
    let fileCount: Int
    /// The read stopped at its limit, so a folder without rows may have files.
    let isPartial: Bool
    private let childrenByDirectory: [String: [WorkspaceFileNode]]

    init(nodes: [WorkspaceFileNode], isPartial: Bool = false) {
        self.nodes = nodes
        self.isPartial = isPartial
        fileCount = nodes.lazy.filter { !$0.isDirectory }.count
        childrenByDirectory = Dictionary(grouping: nodes) {
            WorkspaceFilesTree.directoryID(rootID: $0.rootID, relativePath: $0.parentRelativePath)
        }.mapValues { children in
            // The index sorts by name; directories go first, as in the design.
            children.filter(\.isDirectory) + children.filter { !$0.isDirectory }
        }
    }

    func children(of directoryID: String) -> [WorkspaceFileNode] {
        childrenByDirectory[directoryID] ?? []
    }
}

struct WorkspaceFilesTreeRow: Identifiable, Equatable {
    let node: WorkspaceFileNode
    let depth: Int
    let isOpen: Bool

    var id: String { node.id }
}

enum WorkspaceFilesTree {
    /// As many rows of one folder as the Files shelf shows. Open directories
    /// count, so one with thousands of files cannot fill the list.
    static let rowLimit = 180

    static func directoryID(rootID: String, relativePath: String) -> String { "\(rootID):\(relativePath)" }

    /// What a folder without rows says. The folders are read in their order, so
    /// one that comes after the last row was not reached before the limit.
    static func noteWithoutRows(for rootID: String, in snapshot: WorkspaceFileIndexSnapshot) -> String {
        guard snapshot.isTruncated, let last = snapshot.nodes.last?.rootID,
              let lastIndex = snapshot.roots.firstIndex(where: { $0.id == last }),
              let index = snapshot.roots.firstIndex(where: { $0.id == rootID }), index > lastIndex
        else { return "Empty" }
        return "Not listed"
    }

    static func directoryID(of node: WorkspaceFileNode) -> String {
        directoryID(rootID: node.rootID, relativePath: node.relativePath)
    }

    /// The rows to show under a folder, and whether there are more.
    static func rows(
        under rootID: String,
        in contents: WorkspaceFilesContents,
        openDirectoryIDs: Set<String>,
        limit: Int = rowLimit
    ) -> (rows: [WorkspaceFilesTreeRow], hasMore: Bool) {
        var rows: [WorkspaceFilesTreeRow] = []

        /// False when the limit was reached.
        func add(_ directoryID: String, depth: Int) -> Bool {
            for node in contents.children(of: directoryID) {
                guard rows.count < limit else { return false }
                let id = self.directoryID(of: node)
                let isOpen = node.isDirectory && openDirectoryIDs.contains(id)
                rows.append(WorkspaceFilesTreeRow(node: node, depth: depth, isOpen: isOpen))
                if isOpen, !add(id, depth: depth + 1) { return false }
            }
            return true
        }

        let isComplete = add(directoryID(rootID: rootID, relativePath: ""), depth: 0)
        return (rows, !isComplete)
    }

    /// The files of the open task in one list: what is in its own folder, then
    /// each other result or input as one row.
    static func taskRows(
        of roots: [WorkspaceFileRoot],
        in contents: WorkspaceFilesContents,
        openDirectoryIDs: Set<String>,
        limit: Int = rowLimit
    ) -> (rows: [WorkspaceFilesTreeRow], hasMore: Bool) {
        let ownFolder = roots.first { $0.kind == .taskFolder && $0.isDirectory }
        var rows: [WorkspaceFilesTreeRow] = []
        var hasMore = false
        for root in roots {
            let isWrapped = root.isDirectory && root.id != ownFolder?.id
            guard !contents.children(of: directoryID(rootID: root.id, relativePath: "")).isEmpty else { continue }
            guard rows.count < limit else { return (rows, true) }
            if isWrapped {
                let folder = node(for: root)
                let isOpen = openDirectoryIDs.contains(directoryID(of: folder))
                rows.append(WorkspaceFilesTreeRow(node: folder, depth: 0, isOpen: isOpen))
                guard isOpen else { continue }
            }
            let inside = self.rows(
                under: root.id, in: contents, openDirectoryIDs: openDirectoryIDs, limit: limit - rows.count
            )
            rows += inside.rows.map {
                WorkspaceFilesTreeRow(node: $0.node, depth: $0.depth + (isWrapped ? 1 : 0), isOpen: $0.isOpen)
            }
            hasMore = hasMore || inside.hasMore
        }
        return (rows, hasMore)
    }

    /// A folder that is a row and not a heading.
    private static func node(for root: WorkspaceFileRoot) -> WorkspaceFileNode {
        WorkspaceFileNode(
            id: root.id, rootID: root.id, path: root.path, relativePath: "",
            name: (root.path as NSString).lastPathComponent, isDirectory: true, depth: 0,
            size: 0, modifiedAt: nil, destination: nil
        )
    }

    /// Every directory that has to be open for a file to show.
    static func directoryIDs(above node: WorkspaceFileNode) -> [String] {
        var ids: [String] = []
        var path = ""
        for part in node.relativePath.split(separator: "/").dropLast() {
            path = path.isEmpty ? String(part) : "\(path)/\(part)"
            ids.append(directoryID(rootID: node.rootID, relativePath: path))
        }
        return ids
    }

    static func symbolName(for path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "sql": "chevron.left.forwardslash.chevron.right"
        case "csv", "tsv", "xls", "xlsx": "tablecells"
        case "md", "markdown", "qmd", "txt": "doc.text"
        case "json", "geojson", "ipynb": "curlybraces"
        default: Formatters.fileIcon(for: path)
        }
    }
}
