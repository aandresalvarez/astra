import Foundation
import ASTRAPersistence
@testable import ASTRA

/// Files that exist only in memory, for the tests of the Files views.
enum WorkspaceFilesFixture {
    static let mainPath = "/tmp/files-tests/example"
    static let addedPath = "/tmp/files-tests/code"

    static let places = WorkspaceFilesPlaces(primaryPath: mainPath, additionalPaths: [addedPath])

    static func root(
        _ path: String, kind: WorkspaceFileRoot.Kind = .primary, isDirectory: Bool = true
    ) -> WorkspaceFileRoot {
        WorkspaceFileRoot(
            id: WorkspaceFilesFolder.id(kind: kind, path: path), kind: kind,
            title: (path as NSString).lastPathComponent, path: path, isDirectory: isDirectory
        )
    }

    /// A path that ends in "/" is a directory.
    static func nodes(_ relativePaths: [String], in root: WorkspaceFileRoot) -> [WorkspaceFileNode] {
        relativePaths.map { path in
            let isDirectory = path.hasSuffix("/")
            let relative = isDirectory ? String(path.dropLast()) : path
            return WorkspaceFileNode(
                id: "\(root.id):\(root.path)/\(relative)", rootID: root.id,
                path: root.isDirectory ? "\(root.path)/\(relative)" : root.path,
                relativePath: relative, name: (relative as NSString).lastPathComponent, isDirectory: isDirectory,
                depth: relative.split(separator: "/").count - 1, size: 1, modifiedAt: nil, destination: nil
            )
        }
    }

    static func snapshot(
        _ files: [(WorkspaceFileRoot, [String])], isTruncated: Bool = false
    ) -> WorkspaceFileIndexSnapshot {
        WorkspaceFileIndexSnapshot(
            roots: files.map(\.0), nodes: files.flatMap { nodes($0.1, in: $0.0) }, errors: [], isTruncated: isTruncated
        )
    }

    static func document(
        _ path: String, content: String = "text", kind: ShelfTextDocumentKind = .text
    ) -> ShelfMarkdownDocument {
        ShelfMarkdownDocument(
            id: path, fileURL: URL(fileURLWithPath: path), title: (path as NSString).lastPathComponent, kind: kind,
            content: content, savedContent: content, fileByteSize: Int64(content.utf8.count), modifiedAt: nil,
            isLargePreview: false, imagePreview: nil, imageSize: nil, formattedJSONContent: nil,
            jsonErrorMessage: nil, errorMessage: nil, saveErrorMessage: nil, contentSignature: "\(path)|\(content)"
        )
    }
}

extension ShelfMarkdownSession {
    var selectedDocument: ShelfMarkdownDocument? { selectedDocumentID.flatMap(document(withID:)) }

    /// Reads a file and selects it.
    @discardableResult
    func open(_ url: URL) async -> Bool { await load(prepareLoad(url)) }
}

/// A loader that answers a file when the test says so.
actor GatedShelfDocumentLoader: ShelfDocumentLoading {
    private var held: Set<String>
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var contents: [String: String] = [:]
    private(set) var loadCount = 0

    init(holding held: Set<String> = []) { self.held = held }

    func loadDocument(at url: URL) async -> ShelfMarkdownDocument {
        loadCount += 1
        if held.contains(url.path) {
            await withCheckedContinuation { waiting[url.path, default: []].append($0) }
        }
        return WorkspaceFilesFixture.document(url.path, content: contents[url.path] ?? "text")
    }

    func isWaiting(for path: String) -> Bool { waiting[path]?.isEmpty == false }

    func hold(_ path: String) { held.insert(path) }

    func setContent(_ content: String, of path: String) { contents[path] = content }

    func release(_ path: String) {
        held.remove(path)
        waiting.removeValue(forKey: path)?.forEach { $0.resume() }
    }
}

/// Reads files as the app does, and gives the answer when the test says so.
actor HeldDiskDocumentLoader: ShelfDocumentLoading {
    private var isHeld = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private(set) var loadCount = 0
    var isWaiting: Bool { !waiting.isEmpty }

    func loadDocument(at url: URL) async -> ShelfMarkdownDocument {
        let document = ShelfMarkdownSession.makeDocument(for: url)
        loadCount += 1
        if isHeld { await withCheckedContinuation { waiting.append($0) } }
        return document
    }

    func hold() { isHeld = true }

    func release() {
        isHeld = false
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

/// A folder on the disk that goes away with the test.
final class FilesTestFolder {
    let url: URL
    private var writeCount = 0

    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("astra-files-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    /// Each write is a second later than the last one: two of them can fall in
    /// one tick of the clock of a disk.
    @discardableResult
    func write(_ text: String, to name: String) throws -> URL {
        let file = url.appendingPathComponent(name)
        try text.write(to: file, atomically: true, encoding: .utf8)
        writeCount += 1
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(writeCount))], ofItemAtPath: file.path
        )
        return file
    }

    func text(of name: String) throws -> String {
        try String(contentsOf: url.appendingPathComponent(name), encoding: .utf8)
    }
}

/// Polls with a limit, never for a fixed time.
@MainActor
func filesTestEventually(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<2_000 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}
