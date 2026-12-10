import Foundation
import ASTRACore
import ASTRAPersistence

// Bare cases moved to ASTRACore/TaskGeneratedFileShelfDestination.swift for
// Track A4 (ASTRAPersistence), which needs the case set as a stored-property
// type; this extension's Shelf-registry-dependent members stay app-side.
extension TaskGeneratedFileShelfDestination {
    var title: String {
        generatedFileDestination.title
    }

    var compactTitle: String {
        generatedFileDestination.compactTitle
    }

    var systemImage: String {
        generatedFileDestination.systemImage
    }

    init?(shelfID: ShelfID) {
        switch shelfID {
        case .browser:
            self = .browser
        case .files:
            self = .files
        case .query:
            self = .query
        case .plan, .appPreview:
            return nil
        }
    }

    var shelfID: ShelfID {
        switch self {
        case .browser:
            .browser
        case .files:
            .files
        case .query:
            .query
        }
    }

    private var generatedFileDestination: ShelfGeneratedFileDestinationMetadata {
        let descriptor = CoreShelfRegistry.requiredDescriptor(for: shelfID)
        guard let destination = descriptor.generatedFileDestination else {
            preconditionFailure("CoreShelfRegistry shelf '\(shelfID.rawValue)' is missing generated-file destination metadata")
        }
        return destination
    }
}

/// A task folder's displayable files, with what every transcript row needs
/// from the whole list worked out once per listing instead of once per row.
/// The list is the whole folder: 31,774 paths on one long task.
struct TaskGeneratedFileListing: Equatable, Sendable {
    static let empty = TaskGeneratedFileListing(paths: [])

    let paths: [String]
    /// Rows whose basename is in here lead with their parent folder
    /// (`TaskFileIndex.displayName`).
    let duplicateBasenames: Set<String>

    init(paths: [String]) {
        self.paths = paths
        duplicateBasenames = TaskFileIndex.duplicateBasenames(in: paths)
    }
}

enum TaskGeneratedFiles: Sendable {
    static func files(in folder: String, fileManager: FileManager = .default) -> [String] {
        files(in: folder, fileManager: fileManager, isCancelled: { false }) ?? []
    }

    /// Through the task-folder inventory, which keeps `entries` for a large
    /// folder and answers from memory while it is unchanged.
    static func files(in folder: String, fileManager: FileManager, isCancelled: () -> Bool) -> [String]? {
        TaskFolderInventory.shared.entries(in: folder, fileManager: fileManager, isCancelled: isCancelled)?.map(\.path)
    }

    /// The listing's values the walk reads in bulk with each directory,
    /// instead of one stat per entry.
    private static let walkKeys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]

    /// The walk behind `files(in:)`, sorted by path. The inventory
    /// (`TaskFolderInventory`, through `TaskGeneratedFileQuerySeam`) calls it,
    /// and so does the fork manifest, whose file copies must not miss one.
    ///
    /// Each entry the enumerator lists that is not a symlink is already named
    /// by its resolved path: the root is resolved before the walk starts and
    /// the enumerator never descends through a link. So its listing values
    /// settle it, with no syscall of its own. Resolving, stat-ing and reading
    /// the attributes of every entry again, several times over, was 9 s of
    /// the 14 s a 30,000-file task folder spent opening. A symlink, or an
    /// entry whose values cannot be read, is still resolved and checked one
    /// at a time, and so is everything when `fileManager` is not the default
    /// one, whose behaviour a test may have replaced.
    static func entries(
        in folder: String, fileManager: FileManager, isCancelled: () -> Bool
    ) -> [TaskGeneratedFileEntry]? {
        walk(in: folder, fileManager: fileManager, isCancelled: isCancelled)?.entries
    }

    /// `entries` and the path of every entry that took the one-at-a-time
    /// path below (a symlink, or values that could not be read).
    static func walk(
        in folder: String, fileManager: FileManager, isCancelled: () -> Bool
    ) -> TaskGeneratedFileWalk? {
        guard !folder.isEmpty else { return TaskGeneratedFileWalk(entries: [], links: []) }
        let rootURL = URL(fileURLWithPath: folder)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let rootPath = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        let hostFileAccess = HostFileAccessBroker(fileManager: fileManager)
        let accessIntent = HostFileAccessIntent.astraManagedStorage(root: rootURL)
        let readsListing = fileManager === FileManager.default
        var rootIsDirectory: ObjCBool = false
        guard hostFileAccess.fileExists(at: rootURL, isDirectory: &rootIsDirectory, intent: accessIntent),
              rootIsDirectory.boolValue,
              let enumerator = hostFileAccess.enumerator(
                at: rootURL,
                includingPropertiesForKeys: walkKeys,
                intent: accessIntent
              ) else {
            return TaskGeneratedFileWalk(entries: [], links: [])
        }

        var entries: [TaskGeneratedFileEntry] = []
        var links: [String] = []
        var linksSeen: [String: TaskGeneratedFileLinkSeen] = [:]
        // The broker's enumerator has already left out, with their subtrees,
        // the entries `shouldSkip` refuses for this intent.
        while let url = enumerator.nextObject() as? URL {
            guard !isCancelled() else { return nil }
            // Prune the whole subtree, before anything in it costs a syscall.
            // An agent that runs `python -m venv` in its task folder adds
            // ~15,000 entries that are all discarded by
            // `shouldDisplayTaskFolderFile` anyway. Filtering them one at a
            // time still walked every one.
            guard !TaskOutputArtifactPathPolicy.isGeneratedDependencyDirectoryName(url.lastPathComponent) else {
                enumerator.skipDescendants()
                continue
            }
            if readsListing, let values = try? url.resourceValues(forKeys: Set(walkKeys)),
               values.isSymbolicLink == false, let isDirectory = values.isDirectory {
                let itemPath = FilePathForm.isStandardizedAbsolute(url.path) ? url.path : url.standardizedFileURL.path
                guard itemPath.hasPrefix(rootPath),
                      shouldDisplayTaskFolderFile(relativePath: String(itemPath.dropFirst(rootPath.count))),
                      !isDirectory else { continue }
                entries.append(TaskGeneratedFileEntry(verifiedPath: itemPath, modifiedAt: values.contentModificationDate))
                continue
            }
            links.append(url.path)
            linksSeen[url.path] = .observe(url.path)
            let itemURL = url
                .resolvingSymlinksInPath()
                .standardizedFileURL
            guard itemURL.path.hasPrefix(rootPath) else { continue }
            let rel = String(itemURL.path.dropFirst(rootPath.count))
            guard shouldDisplayTaskFolderFile(relativePath: rel) else { continue }
            var isDir: ObjCBool = false
            guard hostFileAccess.fileExists(at: itemURL, isDirectory: &isDir, intent: accessIntent) else {
                continue
            }
            if !isDir.boolValue {
                entries.append(TaskGeneratedFileEntry(unverifiedPath: itemURL.path))
            }
        }
        // Links the broker left out (they resolve outside the root) can be
        // pointed inside later with no event under the root.
        for skipped in (enumerator as? HostDirectoryEnumeratorSkips)?.skippedPaths ?? [] {
            links.append(skipped)
            linksSeen[skipped] = .outsideRoot
        }
        return TaskGeneratedFileWalk(entries: entries.sorted { $0.path < $1.path }, links: links, linksSeen: linksSeen)
    }

    static func shouldDisplayTaskFolderFile(relativePath: String) -> Bool {
        TaskOutputArtifactPathPolicy.displayableUserArtifactRelativePath(
            relativePath,
            context: .taskFolder
        ) != nil
    }

    static func filesAsync(in folder: String) async -> [String] {
        await Task.detached(priority: .utility) {
            files(in: folder)
        }.value
    }

    /// Lists `folder` and picks its preferred file of `kind`, both off the
    /// main actor. A view's `Task {}` runs on the main actor, so a pick made
    /// there after `filesAsync` scored every file of the task on it.
    static func preferredFileAsync(_ kind: PreviewKind, in folder: String) async -> String? {
        await Task.detached(priority: .utility) {
            preferredFile(kind, in: files(in: folder), taskFolder: folder)
        }.value
    }

    enum PreviewKind: Sendable {
        case html, markdown, sql
    }

    static func preferredFile(_ kind: PreviewKind, in paths: [String], taskFolder: String = "") -> String? {
        switch kind {
        case .html: preferredHTMLFile(in: paths, taskFolder: taskFolder)
        case .markdown: preferredMarkdownFile(in: paths, taskFolder: taskFolder)
        case .sql: preferredSQLFile(in: paths, taskFolder: taskFolder)
        }
    }

    /// `filesAsync` with the listing's derived facts, all off the main actor.
    static func listingAsync(in folder: String) async -> TaskGeneratedFileListing {
        await Task.detached(priority: .utility) {
            TaskGeneratedFileListing(paths: files(in: folder))
        }.value
    }

    static func markdownFiles(inInputs inputs: [String], fileManager: FileManager = .default) -> [String] {
        previewableFiles(inInputs: inputs, fileManager: fileManager, matches: isMarkdownFile)
    }

    static func sqlFiles(inInputs inputs: [String], fileManager: FileManager = .default) -> [String] {
        previewableFiles(inInputs: inputs, fileManager: fileManager, matches: isSQLFile)
    }

    private static func previewableFiles(
        inInputs inputs: [String],
        fileManager: FileManager,
        matches: (String) -> Bool
    ) -> [String] {
        var paths: [String] = []
        var seen: Set<String> = []

        for input in inputs {
            let path = (input as NSString).expandingTildeInPath
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory) else { continue }

            let candidates: [String]
            if isDirectory.boolValue {
                candidates = files(in: path, fileManager: fileManager).filter(matches)
            } else if matches(path) {
                candidates = [path]
            } else {
                candidates = []
            }

            for candidate in candidates where !seen.contains(candidate) {
                seen.insert(candidate)
                paths.append(candidate)
            }
        }

        return paths.sorted()
    }

    static func preferredHTMLFile(in paths: [String], taskFolder: String = "") -> String? {
        lowestScored(paths.lazy.filter(isHTMLFile)) { htmlPreviewScore(for: $0, taskFolder: taskFolder) }
    }

    static func preferredMarkdownFile(in paths: [String], taskFolder: String = "") -> String? {
        lowestScored(paths.lazy.filter(isMarkdownFile)) { markdownPreviewScore(for: $0, taskFolder: taskFolder) }
    }

    static func preferredSQLFile(in paths: [String], taskFolder: String = "") -> String? {
        lowestScored(paths.lazy.filter(isSQLFile)) { markdownPreviewScore(for: $0, taskFolder: taskFolder) }
    }

    /// The path with the lowest score and, among equal scores, the earliest:
    /// the first element of a stable sort by score. Each path is scored once,
    /// where the sort's comparator scored both sides of every comparison.
    private static func lowestScored<Paths: Sequence, Score: Comparable>(
        _ paths: Paths,
        score: (String) -> Score
    ) -> String? where Paths.Element == String {
        var best: (path: String, score: Score)?
        for path in paths {
            let candidate = score(path)
            if let current = best, !(candidate < current.score) { continue }
            best = (path, candidate)
        }
        return best?.path
    }

    static func isHTMLFile(_ path: String) -> Bool {
        TaskGeneratedFilePathPolicy.isHTMLFile(path)
    }

    static func isMarkdownFile(_ path: String) -> Bool {
        TaskGeneratedFilePathPolicy.isMarkdownFile(path)
    }

    static func isSQLFile(_ path: String) -> Bool {
        TaskGeneratedFilePathPolicy.isSQLFile(path)
    }

    static func isFilesShelfFile(_ path: String) -> Bool {
        ShelfArtifactRouter.isFilesShelfFile(path)
    }

    static func shelfDestination(for path: String) -> TaskGeneratedFileShelfDestination? {
        ShelfArtifactRouter.shelfID(for: path).flatMap(TaskGeneratedFileShelfDestination.init(shelfID:))
    }

    static func shouldLoadGeneratedHTMLOnUserOpen(currentBrowserURL: String, targetPath: String) -> Bool {
        let trimmed = currentBrowserURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.lowercased() != "about:blank" else {
            return true
        }

        guard let currentURL = URL(string: trimmed),
              currentURL.isFileURL else {
            return false
        }

        return currentURL.standardizedFileURL.path == URL(fileURLWithPath: targetPath).standardizedFileURL.path
    }

    static func htmlPreviewSignature(
        for path: String,
        taskID: UUID,
        fileManager: FileManager = .default
    ) -> String {
        previewSignature(for: path, taskID: taskID, fileManager: fileManager)
    }

    static func markdownPreviewSignature(
        for path: String,
        taskID: UUID,
        fileManager: FileManager = .default
    ) -> String {
        previewSignature(for: path, taskID: taskID, fileManager: fileManager)
    }

    private static func previewSignature(
        for path: String,
        taskID: UUID,
        fileManager: FileManager
    ) -> String {
        let attributes = try? fileManager.attributesOfItem(atPath: path)
        let modifiedAt = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = attributes?[.size] as? Int64 ?? 0
        return "\(taskID.uuidString)|\(path)|\(modifiedAt)|\(size)"
    }

    private static func htmlPreviewScore(for path: String, taskFolder: String) -> HTMLPreviewScore {
        let name = URL(fileURLWithPath: path, isDirectory: false).lastPathComponent.lowercased()
        let relativePath = relativePath(for: path, taskFolder: taskFolder)
        return HTMLPreviewScore(
            namePriority: name == "index.html" || name == "index.htm" ? 0 : 1,
            depth: relativePath.split(separator: "/").count,
            relativePath: relativePath.lowercased()
        )
    }

    private static func markdownPreviewScore(for path: String, taskFolder: String) -> MarkdownPreviewScore {
        let name = URL(fileURLWithPath: path, isDirectory: false).lastPathComponent.lowercased()
        let relativePath = relativePath(for: path, taskFolder: taskFolder)
        return MarkdownPreviewScore(
            namePriority: markdownNamePriority(name),
            depth: relativePath.split(separator: "/").count,
            relativePath: relativePath.lowercased()
        )
    }

    private static func markdownNamePriority(_ name: String) -> Int {
        switch name {
        case "readme.md", "readme.markdown", "index.md", "index.markdown":
            0
        default:
            1
        }
    }

    private static func relativePath(for path: String, taskFolder: String) -> String {
        guard !taskFolder.isEmpty else { return path }
        let prefix = taskFolder.hasSuffix("/") ? taskFolder : "\(taskFolder)/"
        guard path.hasPrefix(prefix) else { return path }
        return String(path.dropFirst(prefix.count))
    }

    private struct HTMLPreviewScore: Comparable {
        let namePriority: Int
        let depth: Int
        let relativePath: String

        static func < (lhs: HTMLPreviewScore, rhs: HTMLPreviewScore) -> Bool {
            if lhs.namePriority != rhs.namePriority {
                return lhs.namePriority < rhs.namePriority
            }
            if lhs.depth != rhs.depth {
                return lhs.depth < rhs.depth
            }
            return lhs.relativePath < rhs.relativePath
        }
    }

    private struct MarkdownPreviewScore: Comparable {
        let namePriority: Int
        let depth: Int
        let relativePath: String

        static func < (lhs: MarkdownPreviewScore, rhs: MarkdownPreviewScore) -> Bool {
            if lhs.namePriority != rhs.namePriority {
                return lhs.namePriority < rhs.namePriority
            }
            if lhs.depth != rhs.depth {
                return lhs.depth < rhs.depth
            }
            return lhs.relativePath < rhs.relativePath
        }
    }
}
