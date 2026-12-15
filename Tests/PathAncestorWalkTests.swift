import Foundation
import Testing
import ASTRACore
import ASTRAPersistence

/// A walk toward `/` has to end on every macOS ASTRA supports. On macOS 15
/// `URL.deletingLastPathComponent()` answers `/..` for `/`, so a walk that
/// stopped once a folder's parent was the folder itself never returned for a
/// folder outside any Git checkout: adding a repository folder and sending a
/// message both froze the app. CI runs on a macOS that answers `/`, so these
/// tests pin the list the walks now read instead of the freeze itself.
@Suite("Ancestor walks")
struct PathAncestorWalkTests {
    @Test("A path lists itself and each folder above it, ending at the root")
    func ancestorsEndAtRoot() {
        #expect(FilePathForm.ancestors(of: "/a/b/c") == ["/a/b/c", "/a/b", "/a", "/"])
        #expect(FilePathForm.ancestors(of: "/a") == ["/a", "/"])
        #expect(FilePathForm.ancestors(of: "/") == ["/"])
        #expect(FilePathForm.ancestors(of: "/a/b/") == ["/a/b", "/a", "/"])
        #expect(FilePathForm.ancestors(of: "/a//b") == ["/a/b", "/a", "/"])
        #expect(FilePathForm.ancestors(of: "/Users/me/My Folder/ñ") == ["/Users/me/My Folder/ñ", "/Users/me/My Folder", "/Users/me", "/Users", "/"])
    }

    @Test("A folder whose name starts with a combining mark keeps the folder above it")
    func componentsAreCutAtSlashBytes() {
        // Swift reads the slash and the mark after it as one character, so
        // a character split would lose `/repo` here.
        let marked = "/repo/\u{0301}child/src"
        let ancestors = FilePathForm.ancestors(of: marked)
        // Compared as bytes: `==` on strings would also accept a list that
        // lost or merged the mark.
        let expected: [String] = [marked, "/repo/\u{0301}child", "/repo", "/"]
        let expectedBytes: [[UInt8]] = expected.map { Array($0.utf8) }
        let actualBytes: [[UInt8]] = ancestors.map { Array($0.utf8) }
        #expect(actualBytes == expectedBytes)
        for (folder, parent) in zip(ancestors, ancestors.dropFirst()) {
            #expect(Array((folder as NSString).deletingLastPathComponent.utf8) == Array(parent.utf8))
        }
        #expect(FilePathForm.ancestors(of: "\u{0301}/a").isEmpty)
    }

    @Test("A path that is not absolute has no ancestors to walk")
    func relativePathsListNothing() {
        for path in ["", "a", "a/b", "./a", "../a", "~/a", " /a"] {
            #expect(FilePathForm.ancestors(of: path).isEmpty, "\(path)")
        }
    }

    @Test("The list is as long as the path is deep, whatever Foundation says the root's parent is")
    func listLengthIsThePathDepth() {
        let deep = "/" + (1...40).map { "folder\($0)" }.joined(separator: "/")
        let ancestors = FilePathForm.ancestors(of: deep)
        #expect(ancestors.count == 41)
        #expect(ancestors.first == deep)
        #expect(ancestors.last == "/")
        for (folder, parent) in zip(ancestors, ancestors.dropFirst()) {
            #expect((folder as NSString).deletingLastPathComponent == parent)
        }
        // The answer the open-ended walks relied on. Where it is not `/`
        // (macOS 15 answers `/..`), only a list with an end returns.
        let rootParent = URL(fileURLWithPath: "/", isDirectory: true).deletingLastPathComponent().path
        #expect(FilePathForm.ancestors(of: rootParent).last == "/")
        #expect(FilePathForm.ancestors(of: "/..") == ["/..", "/"])
    }

    @Test("A folder outside any checkout has no checkout root and no Git directory")
    func folderOutsideACheckout() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let folder = try fixture.makeFolder("plain/nested")
        // Nothing above a temporary folder is a checkout; if this machine
        // has one there, the walk has something to find and proves nothing.
        let gitEntriesAbove = FilePathForm.ancestors(of: folder).filter { ancestor in
            FileManager.default.fileExists(atPath: (ancestor as NSString).appendingPathComponent(".git"))
                || FileManager.default.fileExists(atPath: (ancestor as NSString).appendingPathComponent("HEAD"))
        }
        try #require(gitEntriesAbove.isEmpty)

        #expect(GitCheckoutLayout.worktreeRoot(containing: folder) == nil)
        #expect(GitCheckoutLayout.commonDirectory(for: folder) == nil)
        #expect(GitCheckoutLayout.linkedWorktreeCommonDirectory(containing: folder) == nil)
    }

    @Test("A folder inside a checkout still finds the nearest checkout above it")
    func folderInsideACheckout() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let checkout = try fixture.makeFolder("outer")
        _ = try fixture.makeFolder("outer/.git")
        let inner = try fixture.makeFolder("outer/vendor/inner")
        _ = try fixture.makeFolder("outer/vendor/inner/.git")
        let nested = try fixture.makeFolder("outer/vendor/inner/src/deep")
        let plain = try fixture.makeFolder("outer/docs/guide")
        let marked = try fixture.makeFolder("outer/\u{0301}marked/src")

        #expect(GitCheckoutLayout.worktreeRoot(containing: nested) == inner)
        #expect(GitCheckoutLayout.worktreeRoot(containing: inner) == inner)
        #expect(GitCheckoutLayout.worktreeRoot(containing: plain) == checkout)
        #expect(GitCheckoutLayout.worktreeRoot(containing: checkout) == checkout)
        #expect(GitCheckoutLayout.worktreeRoot(containing: marked) == checkout)
        #expect(GitCheckoutLayout.commonDirectory(for: marked) == checkout + "/.git")
        #expect(GitCheckoutLayout.commonDirectory(for: nested) == inner + "/.git")
        #expect(GitCheckoutLayout.commonDirectory(for: plain) == checkout + "/.git")
    }

    private struct Fixture {
        let base: URL

        init() throws {
            base = FileManager.default.temporaryDirectory
                .appendingPathComponent("astra-ancestor-walk-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        }

        /// Creates `relativePath` under the fixture and returns it spelled the
        /// way `GitCheckoutLayout` standardizes paths.
        func makeFolder(_ relativePath: String) throws -> String {
            let url = base.appendingPathComponent(relativePath, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return URL(fileURLWithPath: url.path).standardizedFileURL.path
        }

        func remove() {
            try? FileManager.default.removeItem(at: base)
        }
    }
}
