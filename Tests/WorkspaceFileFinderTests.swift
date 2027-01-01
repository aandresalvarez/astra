import Foundation
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

@Suite("Workspace file finder")
@MainActor
struct WorkspaceFileFinderTests {
    private typealias Fixture = WorkspaceFilesFixture

    private static let main = Fixture.root(Fixture.mainPath)

    private func hits(_ text: String, in paths: [String], limit: Int = 30) -> [String] {
        WorkspaceFileSearch.result(
            for: WorkspaceFileSearch.words(in: text), in: Fixture.nodes(paths, in: Self.main),
            roots: [Self.main], limit: limit
        ).hits.map(\.name)
    }

    private func finder(_ source: GatedFilesSource) -> WorkspaceFileFinder {
        WorkspaceFileFinder(source: source, pause: .zero)
    }

    // MARK: Order

    @Test("An exact name comes first, then its start, a word in it, a part of it, and the folder")
    func order() {
        let paths = [
            "counts/readme.md", "discounts.csv", "row-counts.csv", "counts-by-site.csv", "deep/er/counts.sql", "other.md"
        ]
        #expect(hits("counts", in: paths) == [
            "counts.sql", "counts-by-site.csv", "row-counts.csv", "discounts.csv", "readme.md"
        ])
    }

    @Test("Of two equal matches the one closer to the top comes first, then the shorter name")
    func ties() {
        #expect(hits("notes", in: ["a/b/notes-1.md", "a/notes-1.md", "notes-long.md", "notes-1.md"])
            == ["notes-1.md", "notes-long.md", "notes-1.md", "notes-1.md"])
    }

    @Test("Every word has to match, in any case and any order")
    func words() {
        let paths = ["models/visits.sql", "tests/visits.sql", "models/lab.sql"]
        #expect(hits("VISITS models", in: paths) == ["visits.sql"])
        #expect(hits("visits nothing", in: paths).isEmpty)
        #expect(hits("  ", in: paths).isEmpty)
    }

    @Test("Directories are no hits, and neither is the path above the workspace folder")
    func onlyFilesBelowTheFolder() {
        #expect(hits("models", in: ["models/", "other.md"]).isEmpty)
        #expect(hits("files-tests", in: ["other.md"]).isEmpty)
    }

    @Test("A file that two folders list is one hit")
    func nestedFolders() {
        let inner = Fixture.root(Fixture.mainPath + "/reports", kind: .additional)
        let result = WorkspaceFileSearch.result(
            for: ["a"], in: Fixture.nodes(["reports/a.md"], in: Self.main) + Fixture.nodes(["a.md"], in: inner),
            roots: [Self.main, inner], limit: 30
        )
        #expect(result.hits.map(\.folder) == ["reports"])
    }

    @Test("At most 30 files, and it says when there are more", arguments: [(30, false), (31, true)])
    func limit(count: Int, hasMore: Bool) async {
        let files = (0..<count).map { "note-\($0).md" }
        let finder = finder(GatedFilesSource(cached: nil, fresh: Fixture.snapshot([(Self.main, files)]), isReleased: true))
        finder.search("note", in: Fixture.places)
        #expect(await filesTestEventually { !finder.isSearching })
        #expect(finder.hits.count == 30)
        #expect(finder.hasMore == hasMore)
    }

    @Test("A read that stopped at its limit never says that a file is not there", arguments: [false, true])
    func partialRead(isTruncated: Bool) async {
        let files = Fixture.snapshot(
            [(Self.main, ["models/", "models/lab.sql", "notes.md"])], isTruncated: isTruncated
        )
        let finder = finder(GatedFilesSource(cached: nil, fresh: files, isReleased: true))
        #expect(finder.partialCount == nil)
        finder.search("visits", in: Fixture.places)
        #expect(await filesTestEventually { !finder.isSearching })
        // Directories are no files.
        #expect(finder.partialCount == (isTruncated ? 2 : nil))
        finder.clear()
        #expect(finder.partialCount == nil)
    }

    @Test("The words for no hit name how many files were read")
    func nothingFound() {
        #expect(WorkspaceFileSearch.nothingFound(partialCount: nil) == "No files match.")
        #expect(WorkspaceFileSearch.nothingFound(partialCount: 5_000)
            == "Not found in the first \(5_000.formatted()) files.")
    }

    // MARK: Time

    @Test("What is known shows while the folders are read, and the search is open until then")
    func cachedFirst() async {
        let source = GatedFilesSource(
            cached: Fixture.snapshot([(Self.main, ["note-old.md"])]),
            fresh: Fixture.snapshot([(Self.main, ["note-new.md", "note-old.md"])])
        )
        let finder = finder(source)
        finder.search("note", in: Fixture.places)
        #expect(await filesTestEventually { finder.hits.map(\.name) == ["note-old.md"] })
        #expect(finder.isSearching)

        await source.release()
        #expect(await filesTestEventually { !finder.isSearching })
        #expect(Set(finder.hits.map(\.name)) == ["note-old.md", "note-new.md"])
        #expect(finder.hits.first?.folder == "example")
    }

    @Test("Typing on reads the folders once, and only the last text is answered")
    func typing() async {
        let source = GatedFilesSource(cached: nil, fresh: Fixture.snapshot([(Self.main, ["visits.sql", "lab.sql"])]))
        let finder = finder(source)
        finder.search("visits", in: Fixture.places)
        #expect(await filesTestEventually { await source.readCount == 1 })
        finder.search("la", in: Fixture.places)
        finder.search("lab", in: Fixture.places)
        await source.release()
        #expect(await filesTestEventually { !finder.isSearching })
        #expect(finder.hits.map(\.name) == ["lab.sql"])
        #expect(await source.readCount == 1)
    }

    @Test("Return opens nothing of an older text while the new one is searched")
    func bestHit() async {
        let source = GatedFilesSource(
            cached: nil, fresh: Fixture.snapshot([(Self.main, ["visits.sql", "lab.sql"])]), isReleased: true
        )
        let finder = finder(source)
        finder.search("visits", in: Fixture.places)
        #expect(await filesTestEventually { !finder.isSearching })
        #expect(finder.bestHit(for: " Visits ")?.name == "visits.sql")

        finder.search("lab", in: Fixture.places)
        #expect(finder.hits.map(\.name) == ["visits.sql"], "They stay on screen")
        #expect(finder.bestHit(for: "lab") == nil)
        #expect(await filesTestEventually { !finder.isSearching })
        #expect(finder.bestHit(for: "lab")?.name == "lab.sql")
        #expect(finder.bestHit(for: "visits") == nil)
        finder.clear()
        #expect(finder.bestHit(for: "lab") == nil)
    }

    @Test("Clearing ends the search, and its answer does not come back")
    func clearing() async {
        let source = GatedFilesSource(cached: nil, fresh: Fixture.snapshot([(Self.main, ["visits.sql"])]))
        let finder = finder(source)
        finder.search("visits", in: Fixture.places)
        #expect(await filesTestEventually { await source.readCount == 1 })
        finder.clear()
        #expect(!finder.isSearching)

        await source.release()
        // A new search waits for the same source, so the old answer had its turn.
        finder.search("nothing", in: Fixture.places)
        #expect(await filesTestEventually { !finder.isSearching })
        #expect(finder.hits.isEmpty)
        #expect(await source.readCount == 2)
    }

    @Test("Another workspace starts with its own files")
    func otherWorkspace() async {
        let source = GatedFilesSource(cached: nil, fresh: Fixture.snapshot([(Self.main, ["visits.sql"])]), isReleased: true)
        let finder = finder(source)
        finder.search("visits", in: Fixture.places)
        #expect(await filesTestEventually { !finder.isSearching })
        finder.search("visits", in: WorkspaceFilesPlaces(primaryPath: "/tmp/files-tests/other", additionalPaths: []))
        #expect(await filesTestEventually { !finder.isSearching })
        #expect(await source.readCount == 2)
    }
}
