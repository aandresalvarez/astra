import Foundation
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

@Suite("Workspace files tree")
struct WorkspaceFilesTreeTests {
    private typealias Fixture = WorkspaceFilesFixture

    private func contents(_ paths: [String], in root: WorkspaceFileRoot) -> WorkspaceFilesContents {
        WorkspaceFilesContents(nodes: Fixture.nodes(paths, in: root))
    }

    private func names(_ rows: [WorkspaceFilesTreeRow]) -> [String] { rows.map(\.node.name) }

    // MARK: Folders and what they are for

    @Test("Added folders come first, the main folder last, and only added ones can go")
    func folderOrder() {
        let listed = Fixture.places.listedFolders
        #expect(listed.map(\.path) == [Fixture.addedPath, Fixture.mainPath])
        #expect(listed.map(\.canRemove) == [true, false])
        // The index reads them in the order of the settings.
        #expect(Fixture.places.folders.map(\.path) == [Fixture.mainPath, Fixture.addedPath])
    }

    @Test("The same folder twice is one folder, and without folders there are none")
    func repeatedAndMissingFolders() {
        let twice = WorkspaceFilesPlaces(primaryPath: Fixture.mainPath, additionalPaths: [Fixture.mainPath + "/"])
        #expect(twice.listedFolders.map(\.isMain) == [true])
        #expect(WorkspaceFilesPlaces(primaryPath: "", additionalPaths: []).listedFolders.isEmpty)
    }

    @Test("A folder says what it is for", arguments: [
        (true, true, false, "Where tasks save their files"),
        (false, true, false, "Read and write"),
        (false, true, true, "Read only in this task"),
        (true, true, true, "Read only in this task"),
        (true, false, false, "Not found on this Mac"),
        (false, false, true, "Not found on this Mac")
    ])
    func roles(isMain: Bool, isFound: Bool, isReadOnly: Bool, expected: String) {
        let folder = WorkspaceFilesFolder(path: "/tmp/files-tests/any", title: "any", isMain: isMain)
        let role = WorkspaceFilesFolderRole(folder: folder, isFound: isFound, isReadOnly: isReadOnly)
        #expect(role.text == expected)
    }

    @Test("Folders have the IDs of the index, so the shelf and the page share its cache")
    func rootsMatchTheIndex() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("astra-files-tree-\(UUID())")
        let main = base.appendingPathComponent("main"), added = base.appendingPathComponent("added")
        for folder in [main, added.appendingPathComponent(".git")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: base) }

        let missing = base.appendingPathComponent("gone").path
        let places = WorkspaceFilesPlaces(primaryPath: main.path, additionalPaths: [added.path, missing])
        let roots = WorkspaceFilesReader.existingRoots(of: places)
        #expect(roots.map(\.id) == Array(places.folders.map(\.id).prefix(2)))
        #expect(roots.map(\.isGitRepository) == [false, true])

        let workspace = Workspace(name: "Files", primaryPath: main.path)
        workspace.additionalPaths = [added.path, missing]
        #expect(roots == WorkspaceFileIndexService.roots(workspace: workspace, task: nil))
    }

    @Test("A file is named by its workspace folder, the closest one, or its path")
    func folderLabels() {
        let nested = WorkspaceFilesPlaces(
            primaryPath: Fixture.mainPath, additionalPaths: [Fixture.mainPath + "/reports", Fixture.addedPath]
        )
        func label(_ path: String) -> String { nested.folderLabel(for: URL(fileURLWithPath: path)) }
        #expect(label(Fixture.mainPath + "/notes.md") == "example")
        #expect(label(Fixture.mainPath + "/reports/2026/a.md") == "reports/2026")
        #expect(label(Fixture.addedPath + "/models/visits.sql") == "code/models")
        // Not inside "code", although the path starts with the same letters.
        #expect(label("/tmp/files-tests/code-old/a.md") == "/tmp/files-tests/code-old")
        // The same folder under its other name, also when it is not there.
        #expect(label("/private" + Fixture.mainPath + "/gone/a.md") == "example/gone")
    }

    // MARK: Rows

    private let paths = ["README.md", "models/", "models/lab.sql", "models/visits.sql", "models/old/", "models/old/a.sql", "tests/"]

    @Test("Directories come first, and show their files only when open")
    func rows() {
        let root = Fixture.root(Fixture.mainPath)
        let contents = contents(paths, in: root)
        let models = WorkspaceFilesTree.directoryID(rootID: root.id, relativePath: "models")

        let closed = WorkspaceFilesTree.rows(under: root.id, in: contents, openDirectoryIDs: [])
        #expect(names(closed.rows) == ["models", "tests", "README.md"])
        #expect(!closed.hasMore)

        let open = WorkspaceFilesTree.rows(under: root.id, in: contents, openDirectoryIDs: [models])
        #expect(names(open.rows) == ["models", "old", "lab.sql", "visits.sql", "tests", "README.md"])
        #expect(open.rows.map(\.depth) == [0, 1, 1, 1, 0, 0])
        #expect(open.rows.map(\.isOpen) == [true, false, false, false, false, false])
    }

    @Test("An open directory inside a closed one stays out of sight")
    func openInsideClosed() {
        let root = Fixture.root(Fixture.mainPath)
        let old = WorkspaceFilesTree.directoryID(rootID: root.id, relativePath: "models/old")
        let listed = WorkspaceFilesTree.rows(under: root.id, in: contents(paths, in: root), openDirectoryIDs: [old])
        #expect(names(listed.rows) == ["models", "tests", "README.md"])
    }

    @Test("A long folder stops at the limit and says that there is more", arguments: [(180, false), (181, true)])
    func limit(count: Int, hasMore: Bool) {
        let root = Fixture.root(Fixture.mainPath)
        let contents = contents((0..<count).map { "file-\($0).txt" }, in: root)
        let listed = WorkspaceFilesTree.rows(under: root.id, in: contents, openDirectoryIDs: [])
        #expect(listed.rows.count == 180)
        #expect(listed.hasMore == hasMore)
    }

    @Test("A folder that the read did not reach is not called empty")
    func notListed() {
        let main = Fixture.root(Fixture.mainPath), added = Fixture.root(Fixture.addedPath, kind: .additional)
        func note(_ root: WorkspaceFileRoot, _ files: [(WorkspaceFileRoot, [String])], isTruncated: Bool) -> String {
            WorkspaceFilesTree.noteWithoutRows(for: root.id, in: Fixture.snapshot(files, isTruncated: isTruncated))
        }
        #expect(note(added, [(main, ["a.md"]), (added, [])], isTruncated: true) == "Not listed")
        #expect(note(added, [(main, ["a.md"]), (added, [])], isTruncated: false) == "Empty")
        // Read before the limit came, and empty.
        #expect(note(main, [(main, []), (added, ["a.md"])], isTruncated: true) == "Empty")
    }

    @Test("Folders with the same directory names open apart")
    func rootsAreApart() {
        let main = Fixture.root(Fixture.mainPath), added = Fixture.root(Fixture.addedPath, kind: .additional)
        let contents = WorkspaceFilesContents(
            nodes: Fixture.nodes(["models/", "models/a.sql"], in: main) + Fixture.nodes(["models/", "models/b.sql"], in: added)
        )
        let open: Set = [WorkspaceFilesTree.directoryID(rootID: added.id, relativePath: "models")]
        #expect(names(WorkspaceFilesTree.rows(under: main.id, in: contents, openDirectoryIDs: open).rows) == ["models"])
        #expect(names(WorkspaceFilesTree.rows(under: added.id, in: contents, openDirectoryIDs: open).rows) == ["models", "b.sql"])
    }

    @Test("The files of a task are one list: its folder, then results and inputs as rows")
    func taskRows() {
        let own = Fixture.root("/tmp/files-tests/task", kind: .taskFolder)
        let result = Fixture.root("/tmp/files-tests/result", kind: .taskFolder)
        let empty = Fixture.root("/tmp/files-tests/empty", kind: .taskFolder)
        let input = Fixture.root("/tmp/files-tests/brief.md", kind: .input, isDirectory: false)
        let contents = WorkspaceFilesContents(
            nodes: Fixture.nodes(["notes.md"], in: own) + Fixture.nodes(["table.csv"], in: result)
                + Fixture.nodes(["brief.md"], in: input)
        )
        let roots = [own, result, empty, input]
        let closed = WorkspaceFilesTree.taskRows(of: roots, in: contents, openDirectoryIDs: [])
        #expect(names(closed.rows) == ["notes.md", "result", "brief.md"])

        let resultID = WorkspaceFilesTree.directoryID(of: closed.rows[1].node)
        let open = WorkspaceFilesTree.taskRows(of: roots, in: contents, openDirectoryIDs: [resultID])
        #expect(names(open.rows) == ["notes.md", "result", "table.csv", "brief.md"])
        #expect(open.rows.map(\.depth) == [0, 0, 1, 0])
        #expect(WorkspaceFilesTree.taskRows(of: [], in: .empty, openDirectoryIDs: []).rows.isEmpty)
    }

    @Test("A task that ran shows its files by folder or by request, and a draft only its files")
    func taskList() {
        func shown(hasRun: Bool, hasFiles: Bool, byRequest: Bool) -> WorkspaceFilesTaskList? {
            WorkspaceFilesTaskList(hasRun: hasRun, hasFiles: hasFiles, byRequest: byRequest)
        }
        #expect(shown(hasRun: true, hasFiles: true, byRequest: false) == .files)
        // It can have changed only files of the workspace.
        #expect(shown(hasRun: true, hasFiles: false, byRequest: false) == .noFiles)
        #expect(shown(hasRun: true, hasFiles: false, byRequest: true) == .byRequest)
        #expect(shown(hasRun: false, hasFiles: true, byRequest: true) == .files)
        #expect(shown(hasRun: false, hasFiles: false, byRequest: true) == nil)
    }

    @Test("The directories above a file are the ones to open for it")
    func directoriesAbove() throws {
        let root = Fixture.root(Fixture.mainPath)
        let file = try #require(Fixture.nodes(["models/old/a.sql"], in: root).first)
        let ids = WorkspaceFilesTree.directoryIDs(above: file)
        #expect(ids == ["models", "models/old"].map { WorkspaceFilesTree.directoryID(rootID: root.id, relativePath: $0) })
        let listed = WorkspaceFilesTree.rows(under: root.id, in: contents(paths, in: root), openDirectoryIDs: Set(ids))
        #expect(names(listed.rows).contains("a.sql"))
    }
}

/// The model behind the tree: what it shows while it reads, and after.
@Suite("Workspace files tree model")
@MainActor
struct WorkspaceFilesTreeModelTests {
    private typealias Fixture = WorkspaceFilesFixture

    /// Two workspaces, by their main folder.
    private static let first = Fixture.mainPath
    private static let second = Fixture.addedPath

    private static func places(_ path: String) -> WorkspaceFilesPlaces {
        WorkspaceFilesPlaces(primaryPath: path, additionalPaths: [])
    }

    @Test("What an earlier read left shows first, then the folders as they are")
    func cachedThenFresh() async {
        let root = Fixture.root(Fixture.mainPath)
        let source = GatedFilesSource(cached: Fixture.snapshot([(root, ["old.md"])]), fresh: Fixture.snapshot([(root, ["new.md"])]))
        let model = WorkspaceFilesTreeModel(source: source)
        #expect(model.snapshot == nil)

        let read = Task { await model.read(Fixture.places, reason: "test") }
        #expect(await filesTestEventually { model.contents.nodes.map(\.name) == ["old.md"] })
        #expect(model.isReading)

        await source.release()
        await read.value
        #expect(model.contents.nodes.map(\.name) == ["new.md"])
        #expect(!model.isReading)
        // The added folder was not among the folders that exist.
        #expect(Fixture.places.listedFolders.map { model.role(of: $0) } == [.notFound, .savesTaskFiles])
    }

    @Test("A search looks in the files that a later read brings")
    func searchFollowsReads() async {
        let root = Fixture.root(Fixture.mainPath)
        let source = GatedFilesSource(cached: nil, fresh: Fixture.snapshot([(root, ["notes.md", "table.csv"])]))
        let model = WorkspaceFilesTreeModel(source: source)
        await model.search("notes")
        #expect(model.searchResult?.hits.isEmpty == true)

        await source.release()
        await model.read(Fixture.places, reason: "test")
        #expect(model.searchResult?.hits.map(\.name) == ["notes.md"])
        await model.search("")
        #expect(model.searchResult == nil)
    }

    @Test("Return opens a file only of the text that is in the field")
    func bestHit() async {
        let root = Fixture.root(Fixture.mainPath)
        let source = GatedFilesSource(cached: nil, fresh: Fixture.snapshot([(root, ["notes.md", "table.csv"])]), isReleased: true)
        let model = WorkspaceFilesTreeModel(source: source)
        await model.read(Fixture.places, reason: "test")
        await model.search("notes")
        #expect(model.bestHit(for: "notes")?.name == "notes.md")
        // The field is ahead of the search.
        #expect(model.bestHit(for: "table") == nil && model.bestHit(for: "") == nil)
        await model.search("table")
        #expect(model.bestHit(for: "table")?.name == "table.csv")
        await model.search("")
        #expect(model.bestHit(for: "") == nil && model.bestHit(for: "table") == nil)
    }

    @Test("A read of folders that ends late does not replace the one that began after it")
    func olderReadEndsLast() async {
        let source = PlacesFilesSource([Self.first: ["first.md"], Self.second: ["second.md"]], holding: [Self.first])
        let model = WorkspaceFilesTreeModel(source: source)
        let older = Task { await model.read(Self.places(Self.first), reason: "test") }
        #expect(await filesTestEventually { await source.isWaiting(for: Self.first) })

        await model.read(Self.places(Self.second), reason: "test")
        #expect(model.contents.nodes.map(\.name) == ["second.md"])
        #expect(!model.isReading)

        // Nobody cancelled it: only its age says that it is not wanted.
        await source.release(Self.first)
        await older.value
        #expect(model.contents.nodes.map(\.name) == ["second.md"])
        #expect(model.snapshot?.roots.map(\.path) == [Self.second])
    }

    @Test("A read of folders that ends early shows nothing while the one that began after it still reads")
    func olderReadEndsFirst() async {
        let source = PlacesFilesSource(
            [Self.first: ["first.md"], Self.second: ["second.md"]], holding: [Self.first, Self.second]
        )
        let model = WorkspaceFilesTreeModel(source: source)
        let older = Task { await model.read(Self.places(Self.first), reason: "test") }
        #expect(await filesTestEventually { await source.isWaiting(for: Self.first) })
        let newer = Task { await model.read(Self.places(Self.second), reason: "test") }
        #expect(await filesTestEventually { await source.isWaiting(for: Self.second) })

        await source.release(Self.first)
        await older.value
        #expect(model.snapshot == nil && model.contents.nodes.isEmpty)
        #expect(model.isReading)

        await source.release(Self.second)
        await newer.value
        #expect(model.contents.nodes.map(\.name) == ["second.md"])
        #expect(!model.isReading)
    }

    @Test("A search that ends after the field was cleared brings no hits back")
    func olderSearchEndsLast() async {
        let source = PlacesFilesSource([Self.first: ["notes.md"]])
        let model = WorkspaceFilesTreeModel(source: source)
        await model.read(Self.places(Self.first), reason: "test")
        // The older one leaves the main actor to look through the files. This
        // test is next in line there, so it clears the field before the hits
        // are back.
        var hasBegun = false
        let older = Task {
            hasBegun = true
            await model.search("notes")
        }
        while !hasBegun { await Task.yield() }
        await model.search("")
        await older.value
        #expect(model.searchResult == nil)

        await model.search("notes")
        #expect(model.searchResult?.hits.map(\.name) == ["notes.md"])
    }

    @Test("The model knows how many files it has when the read stopped at its limit", arguments: [false, true])
    func partialRead(isTruncated: Bool) async {
        let files = Fixture.snapshot(
            [(Fixture.root(Fixture.mainPath), ["models/", "models/a.sql", "notes.md"])], isTruncated: isTruncated
        )
        let model = WorkspaceFilesTreeModel(source: GatedFilesSource(cached: nil, fresh: files, isReleased: true))
        await model.read(Fixture.places, reason: "test")
        #expect(model.partialCount == (isTruncated ? 2 : nil))
    }
}

/// Files that arrive when the test says so.
actor GatedFilesSource: WorkspaceFilesSource {
    private let cached: WorkspaceFileIndexSnapshot?
    private let fresh: WorkspaceFileIndexSnapshot
    private var isReleased = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private(set) var readCount = 0

    init(cached: WorkspaceFileIndexSnapshot?, fresh: WorkspaceFileIndexSnapshot, isReleased: Bool = false) {
        self.cached = cached
        self.fresh = fresh
        self.isReleased = isReleased
    }

    func cachedFiles(in places: WorkspaceFilesPlaces) async -> WorkspaceFileIndexSnapshot? { cached }

    func files(in places: WorkspaceFilesPlaces) async -> WorkspaceFileIndexSnapshot {
        readCount += 1
        if !isReleased { await withCheckedContinuation { waiting.append($0) } }
        return fresh
    }

    func release() {
        isReleased = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

/// Files of more than one workspace, by its main folder. A folder that is held
/// answers when the test says so.
private actor PlacesFilesSource: WorkspaceFilesSource {
    private let names: [String: [String]]
    private var held: Set<String>
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]

    init(_ names: [String: [String]], holding held: Set<String> = []) {
        self.names = names
        self.held = held
    }

    func cachedFiles(in places: WorkspaceFilesPlaces) async -> WorkspaceFileIndexSnapshot? { nil }

    func files(in places: WorkspaceFilesPlaces) async -> WorkspaceFileIndexSnapshot {
        let path = places.primaryPath
        if held.contains(path) {
            await withCheckedContinuation { waiting[path, default: []].append($0) }
        }
        return WorkspaceFilesFixture.snapshot([(WorkspaceFilesFixture.root(path), names[path] ?? [])])
    }

    func isWaiting(for path: String) -> Bool { waiting[path]?.isEmpty == false }

    func release(_ path: String) {
        held.remove(path)
        waiting.removeValue(forKey: path)?.forEach { $0.resume() }
    }
}
