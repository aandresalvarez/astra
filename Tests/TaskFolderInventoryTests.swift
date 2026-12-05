import CoreServices
import Foundation
import os
import Testing
import ASTRACore
@testable import ASTRA
@testable import ASTRAPersistence

/// `TaskFolderInventory` is the one owner of a task folder's listing. Every
/// answer it gives from memory must be the list a fresh walk would give at
/// that moment, through every kind of change an agent or ASTRA makes.
@Suite("Task folder inventory", .serialized)
struct TaskFolderInventoryTests {
    /// A folder named by its real path, as task folders are. A temporary
    /// folder's path is an alias (`/var` for `/private/var`), under which the
    /// inventory walks again whenever a file appears or goes.
    private static func makeFolder() throws -> URL {
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/astra-inventory-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private static func makeAliasedFolder() throws -> URL {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory())
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .appendingPathComponent("astra-inventory-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private static func write(_ text: String, to url: URL, atomically: Bool = false) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url, options: atomically ? .atomic : [])
    }

    private static func liveWalk(_ folder: URL) -> [TaskGeneratedFileEntry] {
        TaskGeneratedFiles.entries(in: folder.path, fileManager: .default, isCancelled: { false }) ?? []
    }

    private static func inventory(_ barrier: URL) -> TaskFolderInventory {
        TaskFolderInventory(minimumWatchedFileCount: 0, barrierDirectory: barrier)
    }

    private static func seed(_ folder: URL) throws {
        for name in [
            "report.md", "data/table.csv", "data/deep/a/b/c/note.txt", ".hidden-note.md",
            "outputs/turn_001.md", "turns/1.json", "current_state.json", "node_modules/pkg/index.js",
            "sub/.venv/lib/x.py", "jobs/job1/log.txt", "Notes With Spaces.md"
        ] {
            try write("seed \(name)", to: folder.appendingPathComponent(name))
        }
        try quiesce(folder)
    }

    private final class MarkerWaiter: @unchecked Sendable {
        let marker: String
        let seen = DispatchSemaphore(value: 0)
        init(_ marker: String) { self.marker = marker }
    }

    /// Waits until FSEvents has numbered and delivered the events of every
    /// write made under `folder` so far. FSEvents numbers events in order, so
    /// once a marker written now arrives, a stream an inventory starts later
    /// (from the current event id) cannot replay the setup's own writes; a
    /// late one would drop the kept list and make walk counts depend on
    /// timing. The marker goes in the dependency folder, which is never
    /// walked and whose events the inventory ignores.
    private static func quiesce(_ folder: URL) throws {
        let root = folder.path
        let name = ".quiesce-\(UUID().uuidString)"
        let marker = root + "/node_modules/" + name
        let waiter = MarkerWaiter(name)
        // The stream retains the waiter itself, so a callback that arrives
        // during teardown (the marker's removal) never meets a freed one.
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(waiter).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<MarkerWaiter>.fromOpaque(info).retain()
                return info
            },
            release: { info in
                guard let info else { return }
                Unmanaged<MarkerWaiter>.fromOpaque(info).release()
            },
            copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, paths, _, _ in
            guard let info else { return }
            let waiter = Unmanaged<MarkerWaiter>.fromOpaque(info).takeUnretainedValue()
            let names = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            // Matched by its unique name: FSEvents reports the real path
            // (`/private/var`), not the alias the folder may be named by.
            if names.contains(where: { $0.hasSuffix("/" + waiter.marker) }) { waiter.seen.signal() }
        }
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagUseCFTypes)
        let stream = try #require(FSEventStreamCreate(
            nil, callback, &context, [root] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.01, flags))
        FSEventStreamSetDispatchQueue(stream, DispatchQueue(label: "inventory-tests.quiesce"))
        FSEventStreamStart(stream)
        defer {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        try write("q", to: URL(fileURLWithPath: marker))
        let delivered = waiter.seen.wait(timeout: .now() + 10) == .success
        try? FileManager.default.removeItem(atPath: marker)
        #expect(delivered, "FSEvents delivered the quiesce marker")
    }

    @Test("A watched folder answers from memory with exactly what a fresh walk lists, through file changes")
    func fileChangesArePatchedInPlace() throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let inventory = Self.inventory(barrier)
        func read() -> [TaskGeneratedFileEntry] {
            inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) ?? []
        }

        #expect(read() == Self.liveWalk(folder), "first read walks and starts watching")
        #expect(inventory.isWatchingForTesting(folder.path))
        #expect(read() == Self.liveWalk(folder), "second read walks with the stream running and keeps the list")
        let walksBefore = inventory.liveWalkCountForTesting
        #expect(read() == Self.liveWalk(folder))
        #expect(inventory.liveWalkCountForTesting == walksBefore, "third read comes from memory")

        // Each change is followed at once by a read: the barrier must make
        // the change visible even though its event is still in flight.
        let changes: [(String, () throws -> Void)] = [
            ("new file", { try Self.write("new", to: folder.appendingPathComponent("new.md")) }),
            ("new file in an existing folder", { try Self.write("x", to: folder.appendingPathComponent("data/deep/a/new.json")) }),
            ("content edit", { try Self.write("edited", to: folder.appendingPathComponent("report.md")) }),
            ("modification date only", {
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)],
                                                      ofItemAtPath: folder.appendingPathComponent("data/table.csv").path)
            }),
            ("atomic replace", { try Self.write("atomic", to: folder.appendingPathComponent("report.md"), atomically: true) }),
            ("state file save", { try Self.write("{}", to: folder.appendingPathComponent("current_state.json"), atomically: true) }),
            ("write under outputs/", { try Self.write("o", to: folder.appendingPathComponent("outputs/turn_002.md")) }),
            ("write under a dependency folder", { try Self.write("d", to: folder.appendingPathComponent("node_modules/pkg/more.js")) }),
            ("file rename", {
                try FileManager.default.moveItem(at: folder.appendingPathComponent("new.md"),
                                                 to: folder.appendingPathComponent("renamed.md"))
            }),
            ("file removal", { try FileManager.default.removeItem(at: folder.appendingPathComponent("renamed.md")) }),
            ("hidden file", { try Self.write("h", to: folder.appendingPathComponent(".another-hidden")) })
        ]
        for (label, change) in changes {
            try change()
            let walks = inventory.liveWalkCountForTesting
            let answer = read()
            #expect(inventory.liveWalkCountForTesting == walks, "\(label): served from memory")
            #expect(answer == Self.liveWalk(folder), "\(label): same list as a fresh walk")
        }
    }

    @Test("Directory and link changes drop the list, and the next read still matches a fresh walk")
    func directoryChangesRebuild() throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let inventory = Self.inventory(barrier)
        func read() -> [TaskGeneratedFileEntry] {
            inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) ?? []
        }
        _ = read()
        _ = read()

        let changes: [(String, () throws -> Void)] = [
            ("new folder with files", {
                try Self.write("1", to: folder.appendingPathComponent("fresh/one.md"))
                try Self.write("2", to: folder.appendingPathComponent("fresh/inner/two.md"))
            }),
            ("folder rename", {
                try FileManager.default.moveItem(at: folder.appendingPathComponent("fresh"),
                                                 to: folder.appendingPathComponent("moved"))
            }),
            ("folder renamed into a hidden name", {
                try FileManager.default.moveItem(at: folder.appendingPathComponent("moved"),
                                                 to: folder.appendingPathComponent("outputs/moved"))
            }),
            ("folder removal", { try FileManager.default.removeItem(at: folder.appendingPathComponent("data")) }),
            ("symlink to a file inside", {
                try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("link.md"),
                                                           withDestinationURL: folder.appendingPathComponent("report.md"))
            }),
            ("symlink removal", { try FileManager.default.removeItem(at: folder.appendingPathComponent("link.md")) }),
            ("non-ASCII name", { try Self.write("u", to: folder.appendingPathComponent("résumé.md")) })
        ]
        for (label, change) in changes {
            try change()
            #expect(read() == Self.liveWalk(folder), "\(label): same list as a fresh walk")
            #expect(read() == Self.liveWalk(folder), "\(label): and again once rebuilt")
        }
    }

    @Test("A task folder removed and created again is walked, never answered from the old stream")
    func recreatedRootIsWalkedAgain() throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let inventory = Self.inventory(barrier)
        func read() -> [TaskGeneratedFileEntry] {
            inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) ?? []
        }
        _ = read()
        _ = read()
        try FileManager.default.removeItem(at: folder)
        try Self.write("again", to: folder.appendingPathComponent("second-life.md"))
        #expect(read() == Self.liveWalk(folder))
        try Self.write("more", to: folder.appendingPathComponent("third.md"))
        #expect(read() == Self.liveWalk(folder))
        #expect(read() == Self.liveWalk(folder))
    }

    @Test("A change made just before a read is always seen")
    func barrierCoversInFlightEvents() throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let inventory = Self.inventory(barrier)
        _ = inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false })
        _ = inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false })
        let walks = inventory.liveWalkCountForTesting
        for index in 0..<40 {
            let path = folder.appendingPathComponent("burst/f\(index % 4).md").path
            if index == 0 { try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                                    withIntermediateDirectories: true) }
            try Data("\(index)".utf8).write(to: URL(fileURLWithPath: path))
            let listed = inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) ?? []
            #expect(listed == Self.liveWalk(folder), "write \(index) is visible to the read right after it")
        }
        // The directory creation drops the list once; the writes after it are patched.
        #expect(inventory.liveWalkCountForTesting <= walks + 2)
    }

    @Test("Small folders, injected file managers and nothing else are never served from memory")
    func onlyLargeDefaultFoldersAreWatched() throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let inventory = TaskFolderInventory(minimumWatchedFileCount: 50, barrierDirectory: barrier)
        for _ in 0..<3 {
            #expect(inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) == Self.liveWalk(folder))
        }
        #expect(!inventory.isWatchingForTesting(folder.path))
        #expect(inventory.liveWalkCountForTesting == 3)

        let watching = Self.inventory(barrier)
        let other = FileManager()
        for _ in 0..<3 {
            _ = watching.entries(in: folder.path, fileManager: other, isCancelled: { false })
        }
        #expect(!watching.isWatchingForTesting(folder.path))
        #expect(watching.servedFromMemoryCountForTesting == 0)
    }

    @Test("A derived value is kept while the list is unchanged and worked out again after a change")
    func derivedValuesFollowTheList() throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let inventory = Self.inventory(barrier)
        var builds = 0
        func count() -> Int? {
            inventory.derived(in: folder.path, fileManager: .default, key: "count", isCancelled: { false }) { entries in
                builds += 1
                return entries.count
            }
        }
        _ = count()
        _ = count()
        let afterBuild = builds
        #expect(count() == Self.liveWalk(folder).count)
        #expect(builds == afterBuild, "unchanged list: the kept value is returned")

        try Self.write("x", to: folder.appendingPathComponent("added.md"))
        #expect(count() == Self.liveWalk(folder).count)
        #expect(builds == afterBuild + 1, "a patched list is a new version")

        try Self.write("{}", to: folder.appendingPathComponent("current_state.json"), atomically: true)
        try Self.write("y", to: folder.appendingPathComponent("added.md"))
        let beforeEdit = builds
        #expect(count() == Self.liveWalk(folder).count)
        #expect(builds == beforeEdit + 1, "an edited file's new date is a new version too")
        // Let the edit's events land and its re-read window pass, so only
        // the hidden write below can count.
        usleep(1_200_000)
        _ = count()
        let unchanged = builds
        try Self.write("{}", to: folder.appendingPathComponent("current_state.json"), atomically: true)
        _ = count()
        #expect(builds == unchanged, "a hidden file never invalidates the derived value")
    }

    @Test("A cancelled reader is never handed a kept derived value")
    func cancelledReaderGetsNoKeptDerivedValue() throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let inventory = Self.inventory(barrier)
        func count(cancelled: Bool) -> Int? {
            inventory.derived(in: folder.path, fileManager: .default, key: "count", isCancelled: { cancelled }) { $0.count }
        }
        _ = count(cancelled: false)
        #expect(count(cancelled: false) == Self.liveWalk(folder).count, "the value is kept")
        #expect(count(cancelled: true) == nil)
    }

    @Test("Preparing a folder last seen small does not walk it again")
    func prepareSkipsKnownSmallFolders() async throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let inventory = TaskFolderInventory(minimumWatchedFileCount: 50, barrierDirectory: barrier)
        await inventory.prepare(folder.path)
        #expect(inventory.liveWalkCountForTesting == 1, "an unknown folder is walked once to learn its size")
        await inventory.prepare(folder.path)
        #expect(inventory.liveWalkCountForTesting == 1, "a folder known to be small is left to its reader")

        for index in 0..<60 {
            try Self.write("n", to: folder.appendingPathComponent("grown/\(index).md"))
        }
        _ = inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false })
        #expect(inventory.isWatchingForTesting(folder.path), "the reader notices the folder grew past the threshold")
        await inventory.prepare(folder.path)
        let walks = inventory.liveWalkCountForTesting
        #expect(inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) == Self.liveWalk(folder))
        #expect(inventory.liveWalkCountForTesting == walks, "a grown folder is prepared again")
    }

    @Test("A write through one of two hard links leaves both names as a fresh walk lists them")
    func hardLinkedFilesStayCurrent() throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let first = folder.appendingPathComponent("linked-a.md")
        try Self.write("a", to: first)
        try FileManager.default.linkItem(at: first, to: folder.appendingPathComponent("data/linked-b.md"))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)],
                                              ofItemAtPath: first.path)
        let inventory = Self.inventory(barrier)
        func read() -> [TaskGeneratedFileEntry] {
            inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) ?? []
        }
        _ = read()
        _ = read()
        #expect(read() == Self.liveWalk(folder))

        try Self.write("changed through a", to: first)
        #expect(read() == Self.liveWalk(folder), "the other name's new date is listed too")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_650_000_000)],
                                              ofItemAtPath: folder.appendingPathComponent("data/linked-b.md").path)
        #expect(read() == Self.liveWalk(folder))
    }

    @Test("A write through a hard link that goes on after its event drops the list built meanwhile")
    func hardLinkWriteIsFollowedAfterItsEvent() throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let first = folder.appendingPathComponent("linked-a.md")
        try Self.write("a", to: first)
        try FileManager.default.linkItem(at: first, to: folder.appendingPathComponent("data/linked-b.md"))
        let inventory = Self.inventory(barrier)
        func read() -> [TaskGeneratedFileEntry] {
            inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) ?? []
        }
        _ = read()
        _ = read()
        try Self.write("changed through a", to: first)
        // A flush does not wait for an event still in flight: poll, bounded.
        var followed = false
        for _ in 0..<300 where !followed {
            followed = (inventory.hardLinksFollowedForTesting(folder.path) ?? 0) >= 1
            if !followed { usleep(10_000) }
        }
        #expect(followed, "the write through a hard link is followed")
        #expect(read() == Self.liveWalk(folder))
        // The list just built holds the dates a stat found then. The write
        // goes on with no event: stand for it with stale dates and a stamp
        // that no longer matches the file.
        let stale = Self.liveWalk(folder).map {
            $0.path.hasSuffix("linked-a.md") || $0.path.hasSuffix("linked-b.md")
                ? TaskGeneratedFileEntry(verifiedPath: $0.path, modifiedAt: Date(timeIntervalSince1970: 1_500_000_000)) : $0
        }
        #expect(inventory.hasKeptListForTesting(folder.path) == true)
        inventory.overwriteKeptListForTesting(folder.path, stale)
        _ = inventory.hardLinksFollowedForTesting(folder.path, forgetStamps: true)
        #expect(read() == Self.liveWalk(folder), "the changed stat drops the list")
    }

    @Test("A cancelled reader of a watched folder gets nil, not the kept list")
    func cancelledReaderGetsNoKeptEntries() throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let inventory = Self.inventory(barrier)
        _ = inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false })
        _ = inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false })
        #expect(inventory.entries(in: folder.path, fileManager: .default, isCancelled: { true }) == nil)
        #expect(inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) == Self.liveWalk(folder))
    }

    @Test("Links and aliases under hidden folders keep the list equal to a fresh walk")
    func linksUnderHiddenFoldersStayCurrent() throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let report = folder.appendingPathComponent("report.md")
        let inventory = Self.inventory(barrier)
        func read() -> [TaskGeneratedFileEntry] {
            inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) ?? []
        }
        _ = read()
        _ = read()
        #expect(read() == Self.liveWalk(folder))

        // A hidden hard-link alias of a listed file: writing through it
        // changes the listed file's date.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)],
                                              ofItemAtPath: report.path)
        try FileManager.default.linkItem(at: report, to: folder.appendingPathComponent("outputs/alias.md"))
        #expect(read() == Self.liveWalk(folder))
        try Self.write("through the hidden alias", to: folder.appendingPathComponent("outputs/alias.md"))
        #expect(read() == Self.liveWalk(folder), "the listed name's new date is seen")

        // A symlink under a hidden folder that the walk resolves to a listed file.
        try FileManager.default.createSymbolicLink(
            atPath: folder.appendingPathComponent("outputs/link.md").path, withDestinationPath: "../report.md")
        #expect(read() == Self.liveWalk(folder))
    }

    @Test("Forgetting a folder while it is read never uses a released stream")
    func forgetDuringReadsIsSafe() async throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let inventory = Self.inventory(barrier)
        let path = folder.path
        let expected = Self.liveWalk(folder)
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                var matched = true
                for _ in 0..<150 {
                    let read = inventory.entries(in: path, fileManager: .default, isCancelled: { false })
                    matched = matched && read == expected
                }
                return matched
            }
            group.addTask {
                for _ in 0..<150 { inventory.forget(path) }
                return true
            }
            for await matched in group { #expect(matched) }
        }
    }

    @Test("A change to the folder's own permissions is walked again")
    func rootPermissionChangeDropsTheList() throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let inventory = Self.inventory(barrier)
        func read() -> [TaskGeneratedFileEntry] {
            inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) ?? []
        }
        _ = read()
        _ = read()
        #expect(!read().isEmpty)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.path)
        let unreadable = read()
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        #expect(unreadable.isEmpty, "a folder that cannot be read lists nothing, as a fresh walk does")
        #expect(read() == Self.liveWalk(folder))
    }

    @Test("A link whose target appears or goes keeps the list equal to a fresh walk", arguments: [false, true])
    func linkTargetsStayCurrent(underAliasedRoot: Bool) throws {
        // Under an aliased root the walk hides a dangling link, so a new
        // file is walked again; under a real root the link is tracked.
        let folder = underAliasedRoot ? try Self.makeAliasedFolder() : try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        // A dangling link, and one to a folder: neither is listed yet.
        try FileManager.default.createSymbolicLink(
            atPath: folder.appendingPathComponent("alias.md").path, withDestinationPath: "later.md")
        try FileManager.default.createSymbolicLink(
            atPath: folder.appendingPathComponent("data/pointer").path, withDestinationPath: "deep")
        try Self.quiesce(folder)
        let inventory = Self.inventory(barrier)
        func read() -> [TaskGeneratedFileEntry] {
            inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) ?? []
        }
        _ = read()
        _ = read()
        let walks = inventory.liveWalkCountForTesting
        #expect(read() == Self.liveWalk(folder))
        #expect(inventory.liveWalkCountForTesting == walks, "a folder whose links list nothing is still kept")

        try Self.write("now here", to: folder.appendingPathComponent("later.md"))
        #expect(read() == Self.liveWalk(folder), "the alias of the new file is listed")
        try FileManager.default.removeItem(at: folder.appendingPathComponent("later.md"))
        #expect(read() == Self.liveWalk(folder), "and goes with it")
    }

    @Test("A cancelled preparation stops walking")
    func cancelledPreparationStops() async throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let inventory = Self.inventory(barrier)
        await inventory.prepare(folder.path) { true }
        #expect(inventory.liveWalkCountForTesting == 0, "already cancelled: nothing is walked")

        // Cancelled during the first walk: the second walk never starts.
        let polls = OSAllocatedUnfairLock(initialState: 0)
        await inventory.prepare(folder.path) { polls.withLock { $0 += 1; return $0 > 3 } }
        #expect(inventory.liveWalkCountForTesting == 1)
        #expect(!inventory.isWatchingForTesting(folder.path), "a cancelled walk does not start watching")

        let task = Task { await inventory.prepare(folder.path) }
        task.cancel()
        await task.value
        #expect(inventory.liveWalkCountForTesting <= 2, "a cancelled caller walks at most once more")
    }

    @Test("A folder above the task folder losing its permissions is walked again")
    func ancestorPermissionChangeIsSeen() throws {
        let parent = try Self.makeFolder()
        let folder = parent.appendingPathComponent("task", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path)
            try? FileManager.default.removeItem(at: parent)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let inventory = Self.inventory(barrier)
        func read() -> [TaskGeneratedFileEntry] {
            inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) ?? []
        }
        _ = read()
        _ = read()
        #expect(!read().isEmpty)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: parent.path)
        let unreachable = read()
        let freshWhileUnreachable = Self.liveWalk(folder)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path)
        #expect(unreachable == freshWhileUnreachable)
        #expect(read() == Self.liveWalk(folder), "and is kept again once it can be listed")
    }

    @Test("A write to a name outside ASCII that goes on after its event drops the list built meanwhile")
    func nonASCIINameWriteIsFollowedAfterItsEvent() throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let accented = folder.appendingPathComponent("résumé.md")
        try Self.write("a", to: accented)
        let inventory = Self.inventory(barrier)
        func read() -> [TaskGeneratedFileEntry] {
            inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) ?? []
        }
        _ = read()
        _ = read()
        try Self.write("changed", to: accented)
        // A flush does not wait for an event still in flight: poll, bounded.
        var followed = false
        for _ in 0..<300 where !followed {
            followed = (inventory.hardLinksFollowedForTesting(folder.path) ?? 0) >= 1
            if !followed { usleep(10_000) }
        }
        #expect(followed, "the write is followed by stat")
        #expect(read() == Self.liveWalk(folder))
        #expect(inventory.hasKeptListForTesting(folder.path) == true)
        // The write goes on with no event: stale dates, and a stamp that no
        // longer matches the file.
        let stale = Self.liveWalk(folder).map {
            $0.path.hasSuffix(".md") && !$0.path.hasSuffix("report.md")
                ? TaskGeneratedFileEntry(verifiedPath: $0.path, modifiedAt: Date(timeIntervalSince1970: 1_500_000_000)) : $0
        }
        inventory.overwriteKeptListForTesting(folder.path, stale)
        _ = inventory.hardLinksFollowedForTesting(folder.path, forgetStamps: true)
        #expect(read() == Self.liveWalk(folder), "the changed stat drops the list")
    }

    @Test("A task folder whose path is not ASCII is still patched in memory")
    func nonASCIIRootIsPatched() throws {
        let folder = try Self.makeFolder().appendingPathComponent("José ñandú", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let inventory = Self.inventory(barrier)
        func read() -> [TaskGeneratedFileEntry] {
            inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) ?? []
        }
        _ = read()
        _ = read()
        let walks = inventory.liveWalkCountForTesting
        try Self.write("edited", to: folder.appendingPathComponent("report.md"))
        try Self.write("new", to: folder.appendingPathComponent("added.md"))
        #expect(read() == Self.liveWalk(folder))
        #expect(inventory.liveWalkCountForTesting == walks, "plain names under the root are patched, not walked")
    }

    @Test("A folder seen small a while ago is prepared again, so growth is noticed off the main actor")
    func smallFolderMarkExpires() async throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let inventory = TaskFolderInventory(minimumWatchedFileCount: 50, barrierDirectory: barrier, smallFolderMemory: 0)
        await inventory.prepare(folder.path)
        for index in 0..<60 {
            try Self.write("n", to: folder.appendingPathComponent("grown/\(index).md"))
        }
        await inventory.prepare(folder.path)
        #expect(inventory.isWatchingForTesting(folder.path), "preparation noticed the growth")
        await inventory.prepare(folder.path)
        let walks = inventory.liveWalkCountForTesting
        #expect(inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) == Self.liveWalk(folder))
        #expect(inventory.liveWalkCountForTesting == walks, "the reader after it is served from memory")
    }

    @Test("A listed file renamed into a hidden folder leaves the list")
    func renameIntoHiddenFolderRemovesTheEntry() throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let inventory = Self.inventory(barrier)
        func read() -> [TaskGeneratedFileEntry] {
            inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) ?? []
        }
        _ = read()
        _ = read()
        try FileManager.default.moveItem(at: folder.appendingPathComponent("report.md"),
                                         to: folder.appendingPathComponent("outputs/report.md"))
        #expect(read() == Self.liveWalk(folder))
        try FileManager.default.moveItem(at: folder.appendingPathComponent("data/table.csv"),
                                         to: folder.appendingPathComponent(".table.csv"))
        #expect(read() == Self.liveWalk(folder))
    }

    @Test("A watched folder that shrinks below the threshold stops being watched")
    func shrunkFolderIsRetired() throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        for index in 0..<60 {
            try Self.write("n", to: folder.appendingPathComponent("many/\(index).md"))
        }
        let inventory = TaskFolderInventory(minimumWatchedFileCount: 50, barrierDirectory: barrier)
        func read() -> [TaskGeneratedFileEntry] {
            inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) ?? []
        }
        _ = read()
        _ = read()
        #expect(inventory.isWatchingForTesting(folder.path))
        for index in 0..<20 {
            try FileManager.default.removeItem(at: folder.appendingPathComponent("many/\(index).md"))
        }
        #expect(read() == Self.liveWalk(folder))
        #expect(!inventory.isWatchingForTesting(folder.path))
        #expect(read() == Self.liveWalk(folder))
    }

    @Test("A cancelled walk while building keeps nothing")
    func cancelledBuildKeepsNothing() throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let inventory = Self.inventory(barrier)
        _ = inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false })
        #expect(inventory.entries(in: folder.path, fileManager: .default, isCancelled: { true }) == nil)
        let walks = inventory.liveWalkCountForTesting
        #expect(inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) == Self.liveWalk(folder))
        #expect(inventory.liveWalkCountForTesting == walks + 1, "the cancelled build was not kept")
    }

    @Test("A change FSEvents never delivered is in the list after prepare")
    func prepareReplacesAListThatMissedAnEvent() async throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let inventory = Self.inventory(barrier)
        func read() -> [TaskGeneratedFileEntry] {
            inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) ?? []
        }
        _ = read()
        #expect(read() == Self.liveWalk(folder))
        let fresh = Self.liveWalk(folder)
        let missed = Array(fresh.dropFirst())
        inventory.overwriteKeptListForTesting(folder.path, missed)
        #expect(read() == missed, "the kept list alone cannot see a change it was never told about")

        await inventory.prepare(folder.path)
        let walks = inventory.liveWalkCountForTesting
        #expect(read() == fresh, "prepare walks again and keeps that walk")
        #expect(inventory.liveWalkCountForTesting == walks, "read from memory after prepare")
    }

    @Test("A preparation overtaken by another one of the same folder leaves no stale list behind")
    func overtakenPreparationLeavesNoStaleList() async throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        // After warming up, the first walk (A's) waits until the second
        // (B's) has started, and B's waits until A has returned.
        let held = OSAllocatedUnfairLock(initialState: (armed: false, walks: 0))
        let aWalking = DispatchSemaphore(value: 0), bWalking = DispatchSemaphore(value: 0)
        let releaseA = DispatchSemaphore(value: 0), releaseB = DispatchSemaphore(value: 0)
        let inventory = TaskFolderInventory(minimumWatchedFileCount: 0, barrierDirectory: barrier) { path, fileManager, isCancelled in
            let walk = held.withLock { state -> Int in
                guard state.armed else { return 0 }
                state.walks += 1
                return state.walks
            }
            // Bounded: a pooled thread is never held for good.
            if walk == 1 { aWalking.signal(); _ = releaseA.wait(timeout: .now() + 10) }
            if walk == 2 { bWalking.signal(); _ = releaseB.wait(timeout: .now() + 10) }
            return TaskGeneratedFiles.walk(in: path, fileManager: fileManager, isCancelled: isCancelled)
        }
        func read() -> [TaskGeneratedFileEntry] {
            inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) ?? []
        }
        _ = read()
        #expect(read() == Self.liveWalk(folder))
        // A change the stream never delivered: what the preparations are for.
        let stale = Self.liveWalk(folder).map {
            TaskGeneratedFileEntry(verifiedPath: $0.path, modifiedAt: Date(timeIntervalSince1970: 1_500_000_000))
        }
        inventory.overwriteKeptListForTesting(folder.path, stale)
        held.withLock { $0.armed = true }

        let a = Task.detached { await inventory.prepare(folder.path) }
        #expect(aWalking.wait(timeout: .now() + 10) == .success)
        let b = Task.detached { await inventory.prepare(folder.path) }
        #expect(bWalking.wait(timeout: .now() + 10) == .success)
        releaseA.signal()
        await a.value
        // A returned: whatever a reader is handed now is no older than A.
        #expect(read() == Self.liveWalk(folder))
        releaseB.signal()
        await b.value
        #expect(read() == Self.liveWalk(folder))
    }

    @Test("A prepare that finds what the events said keeps the derived values")
    func prepareKeepsDerivedValuesWhenTheListHolds() async throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let inventory = Self.inventory(barrier)
        let builds = OSAllocatedUnfairLock(initialState: 0)
        func count() -> Int? {
            inventory.derived(in: folder.path, fileManager: .default, key: "count", isCancelled: { false }) { entries in
                builds.withLock { $0 += 1 }
                return entries.count
            }
        }
        _ = count()
        _ = count()
        let kept = builds.withLock { $0 }
        await inventory.prepare(folder.path)
        #expect(count() == Self.liveWalk(folder).count)
        #expect(builds.withLock { $0 } == kept, "an unchanged rewalk keeps the version")

        inventory.overwriteKeptListForTesting(folder.path, Array(Self.liveWalk(folder).dropFirst()))
        await inventory.prepare(folder.path)
        #expect(count() == Self.liveWalk(folder).count)
        #expect(builds.withLock { $0 } == kept + 1, "a corrected list is a new version")
    }

    @Test("A link out of the folder that is pointed back in is listed as a fresh walk lists it")
    func outsideLinkRetargetedInside() throws {
        let folder = try Self.makeFolder()
        let outside = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            for url in [folder, outside, barrier] { try? FileManager.default.removeItem(at: url) }
        }
        try Self.seed(folder)
        try Self.write("outside", to: outside.appendingPathComponent("o.md"))
        let hop = outside.appendingPathComponent("hop").path
        try FileManager.default.createSymbolicLink(atPath: hop, withDestinationPath: outside.appendingPathComponent("o.md").path)
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("alias.md").path, withDestinationPath: hop)
        let inventory = Self.inventory(barrier)
        func read() -> [TaskGeneratedFileEntry] {
            inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) ?? []
        }
        _ = read()
        #expect(read() == Self.liveWalk(folder))

        // Only the outside link changes: no event under the task folder.
        try FileManager.default.removeItem(atPath: hop)
        try FileManager.default.createSymbolicLink(atPath: hop, withDestinationPath: folder.appendingPathComponent("report.md").path)
        #expect(read() == Self.liveWalk(folder))
    }

    @Test("A link retargeted between the walk and its sample is not kept", arguments: [false, true])
    func linkRetargetedDuringTheWalkIsNotKept(startsOutside: Bool) throws {
        let folder = try Self.makeFolder()
        let outside = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            for url in [folder, outside, barrier] { try? FileManager.default.removeItem(at: url) }
        }
        try Self.seed(folder)
        try Self.write("outside", to: outside.appendingPathComponent("o.md"))
        let outsideFile = outside.appendingPathComponent("o.md").path
        let insideFile = folder.appendingPathComponent("report.md").path
        let hop = outside.appendingPathComponent("hop").path
        try FileManager.default.createSymbolicLink(atPath: hop, withDestinationPath: startsOutside ? outsideFile : insideFile)
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("alias.md").path, withDestinationPath: hop)
        let walks = OSAllocatedUnfairLock(initialState: 0)
        let inventory = TaskFolderInventory(minimumWatchedFileCount: 0, barrierDirectory: barrier) { path, fileManager, isCancelled in
            let walk = TaskGeneratedFiles.walk(in: path, fileManager: fileManager, isCancelled: isCancelled)
            // The second walk is the one that would be kept: retarget the
            // outside hop just after it passed the link.
            if walks.withLock({ $0 += 1; return $0 }) == 2 {
                try? FileManager.default.removeItem(atPath: hop)
                try? FileManager.default.createSymbolicLink(atPath: hop, withDestinationPath: startsOutside ? insideFile : outsideFile)
            }
            return walk
        }
        func read() -> [TaskGeneratedFileEntry] {
            inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) ?? []
        }
        _ = read()
        _ = read()
        #expect(read() == Self.liveWalk(folder))
    }

    @Test("A folder whose name holds a backslash is watched as the walk enters it")
    func backslashFolderNameIsNotADependencyFolder() throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let odd = folder.appendingPathComponent("scratch\\node_modules", isDirectory: true)
        try FileManager.default.createDirectory(at: odd, withIntermediateDirectories: true)
        let inventory = Self.inventory(barrier)
        func read() -> [TaskGeneratedFileEntry] {
            inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) ?? []
        }
        _ = read()
        #expect(read() == Self.liveWalk(folder))
        let before = Self.liveWalk(folder).count
        try FileManager.default.createSymbolicLink(
            atPath: odd.appendingPathComponent("alias.md").path, withDestinationPath: "../report.md")
        #expect(Self.liveWalk(folder).count == before + 1, "the walk enters it and lists the link")
        #expect(read() == Self.liveWalk(folder))
    }

    @Test("A watched folder nobody reads remembers a bounded number of recent changes")
    func unreadFolderBoundsItsRecentChanges() throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let inventory = Self.inventory(barrier)
        _ = inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false })
        #expect(inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) == Self.liveWalk(folder))
        let churn = folder.appendingPathComponent("data")
        for index in 0..<(TaskFolderInventory.maximumUnsettledForTesting + 500) {
            let file = churn.appendingPathComponent("tmp\(index).md")
            try Data("x".utf8).write(to: file)
            try FileManager.default.removeItem(at: file)
        }
        #expect((inventory.unsettledCountForTesting(folder.path) ?? 0) <= TaskFolderInventory.maximumUnsettledForTesting)
        #expect(inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) == Self.liveWalk(folder))
    }

    @Test("A file changed while no list is kept is re-read when the next list is built", arguments: [false, true])
    func changesWithoutAListAreRemembered(buildLater: Bool) throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let inventory = Self.inventory(barrier)
        func read() -> [TaskGeneratedFileEntry] {
            inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) ?? []
        }
        _ = read()
        #expect(read() == Self.liveWalk(folder))
        // A new directory drops the list; the write after it has no list to patch.
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("fresh"), withIntermediateDirectories: true)
        var dropped = false
        for _ in 0..<300 where !dropped {
            dropped = inventory.hasKeptListForTesting(folder.path) == false
            if !dropped { usleep(10_000) }
        }
        #expect(dropped, "the new directory dropped the list")
        try Self.write("late", to: folder.appendingPathComponent("report.md"))
        // A flush does not wait for an event still in flight: poll, bounded.
        var remembered = false
        for _ in 0..<300 where !remembered {
            remembered = (inventory.unsettledCountForTesting(folder.path) ?? 0) >= 1
            if !remembered { usleep(10_000) }
        }
        #expect(remembered, "remembered with no list kept")
        // Built only after the event's own settle time: the file is still
        // followed for a full interval from the build, as a write paused
        // through it may go on with no further event.
        if buildLater { usleep(1_200_000) }
        #expect(read() == Self.liveWalk(folder))
        if buildLater {
            #expect((inventory.unsettledCountForTesting(folder.path) ?? 0) >= 1, "followed after the build")
        }
    }

    @Test("Too many changes with no list kept retire the stream instead of forgetting changes", arguments: [false, true])
    func overflowRetiresTheStream(withList: Bool) throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let inventory = Self.inventory(barrier)
        func read() -> [TaskGeneratedFileEntry] {
            inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) ?? []
        }
        _ = read()
        #expect(read() == Self.liveWalk(folder))
        if !withList {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("fresh"), withIntermediateDirectories: true)
        }
        let churn = folder.appendingPathComponent("data")
        for index in 0..<(TaskFolderInventory.maximumUnsettledForTesting + 500) {
            try Data("x".utf8).write(to: churn.appendingPathComponent("tmp\(index).md"))
        }
        // A flush does not wait for events still in flight, so poll, with a
        // bound, for the stream to see enough of them to retire.
        var retired = false
        for _ in 0..<500 where !retired {
            _ = inventory.unsettledCountForTesting(folder.path)
            retired = inventory.isRetiredForTesting(folder.path) == true
            if !retired { usleep(10_000) }
        }
        if withList {
            // With a list kept, changes quiet for the settle time are re-read
            // and let go as more arrive; on a slow machine the writes take
            // longer than that, the count never reaches the bound, and the
            // stream rightly stays. Either way no change may be forgotten.
            if !retired {
                #expect((inventory.unsettledCountForTesting(folder.path) ?? 0) < TaskFolderInventory.maximumUnsettledForTesting)
            }
        } else {
            #expect(retired)
        }
        #expect(read() == Self.liveWalk(folder))
    }

    @Test("Lost events retire the stream, with or without a list kept", arguments: [false, true])
    func lostEventsRetireTheStream(withList: Bool) throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let inventory = Self.inventory(barrier)
        func read() -> [TaskGeneratedFileEntry] {
            inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) ?? []
        }
        _ = read()
        if withList { #expect(read() == Self.liveWalk(folder)) }
        let real = try #require(URL(fileURLWithPath: folder.path).resolvingSymlinksInPath().path as String?)
        inventory.applyEventForTesting(folder.path, path: real + "/report.md",
            flags: UInt32(kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemIsFile))
        #expect(inventory.isRetiredForTesting(folder.path) == true, "a later build could not know what was lost")
        #expect(read() == Self.liveWalk(folder))
    }

    @Test("A write during the walk that starts watching a folder is still followed")
    func writeDuringTheFirstWalkIsFollowed() throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let walks = OSAllocatedUnfairLock(initialState: 0)
        let inventory = TaskFolderInventory(minimumWatchedFileCount: 0, barrierDirectory: barrier) { path, fileManager, isCancelled in
            let walk = TaskGeneratedFiles.walk(in: path, fileManager: fileManager, isCancelled: isCancelled)
            // The first walk, before any stream: a write lands as it ends.
            if walks.withLock({ $0 += 1; return $0 }) == 1 {
                try? Data("written during the walk".utf8).write(to: folder.appendingPathComponent("report.md"))
                // Long enough for its event to be history, not in flight,
                // by the time a stream starts.
                usleep(1_500_000)
            }
            return walk
        }
        _ = inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false })
        #expect(inventory.isWatchingForTesting(folder.path))
        // A flush does not wait for an event still in flight: poll, bounded.
        var followed = false
        for _ in 0..<300 where !followed {
            followed = (inventory.unsettledCountForTesting(folder.path) ?? 0) >= 1
            if !followed { usleep(10_000) }
        }
        #expect(followed, "the stream replays the write from before it started")
        #expect(inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) == Self.liveWalk(folder))
    }

    @Test("A file created under an aliased root drops the list and is still followed")
    func fileUnderAliasedRootIsFollowed() throws {
        let folder = try Self.makeAliasedFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let inventory = Self.inventory(barrier)
        func read() -> [TaskGeneratedFileEntry] {
            inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) ?? []
        }
        _ = read()
        _ = read()
        #expect(inventory.hasKeptListForTesting(folder.path) == true)
        // The seed's own writes may still be followed; nothing settles them
        // without a read, so this count only grows from here.
        let before = inventory.unsettledCountForTesting(folder.path) ?? 0
        try Self.write("new", to: folder.appendingPathComponent("added.md"))
        // A flush does not wait for an event still in flight: poll, bounded.
        var dropped = false
        for _ in 0..<300 where !dropped {
            dropped = inventory.hasKeptListForTesting(folder.path) == false
            if !dropped { usleep(10_000) }
        }
        #expect(dropped, "a file appearing may be a dangling link's target")
        #expect((inventory.unsettledCountForTesting(folder.path) ?? 0) > before, "the new file is remembered for the next build")
        #expect(read() == Self.liveWalk(folder))
    }

    @Test("A folder with more links than can be tracked is never watched")
    func tooManyLinksStopsWatching() throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        for index in 0...TaskFolderInventory.maximumKeptLinks {
            try FileManager.default.createSymbolicLink(
                atPath: folder.appendingPathComponent("link\(index).md").path, withDestinationPath: "report.md")
        }
        let inventory = Self.inventory(barrier)
        func read() -> [TaskGeneratedFileEntry] {
            inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) ?? []
        }
        #expect(read() == Self.liveWalk(folder))
        #expect(!inventory.isWatchingForTesting(folder.path), "a walk that cannot be kept starts no stream")
        #expect(read() == Self.liveWalk(folder))
        #expect(!inventory.isWatchingForTesting(folder.path))
    }

    @Test("A walk with an entry it could not verify is walked once per read and never watched")
    func unverifiedWalkIsWalkedOncePerRead() throws {
        let folder = try Self.makeFolder()
        let barrier = try Self.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: barrier)
        }
        try Self.seed(folder)
        let walks = OSAllocatedUnfairLock(initialState: 0)
        let inventory = TaskFolderInventory(minimumWatchedFileCount: 0, barrierDirectory: barrier) { path, fileManager, isCancelled in
            walks.withLock { $0 += 1 }
            guard let walk = TaskGeneratedFiles.walk(in: path, fileManager: fileManager, isCancelled: isCancelled) else { return nil }
            let extra = TaskGeneratedFileEntry(unverifiedPath: (path as NSString).appendingPathComponent("unread.md"))
            return TaskGeneratedFileWalk(entries: walk.entries + [extra], links: walk.links, linksSeen: walk.linksSeen)
        }
        func read() -> [TaskGeneratedFileEntry] {
            inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) ?? []
        }
        _ = read()
        #expect(!inventory.isWatchingForTesting(folder.path), "a walk that cannot be kept starts no stream")
        let before = walks.withLock { $0 }
        _ = read()
        #expect(walks.withLock { $0 } == before + 1, "one walk per read")
        #expect(!inventory.isWatchingForTesting(folder.path))
    }

    @Test("Discovery and the files card read the shared inventory and list what they listed before")
    func sharedReadersMatchTheWalk() async throws {
        let folder = try Self.makeFolder()
        defer {
            TaskFolderInventory.shared.forget(folder.path)
            try? FileManager.default.removeItem(at: folder)
        }
        let count = TaskFolderInventory.shared.minimumWatchedFileCount + 5
        for index in 0..<count {
            try Self.write("f\(index)", to: folder.appendingPathComponent("batch\(index % 9)/file\(index).md"))
        }
        try Self.seed(folder)
        let expectedPaths = Self.liveWalk(folder).map(\.path)
        let expectedDiscovery = TaskOutputDiscovery.walk(in: folder.path, isCancelled: { false })?.files ?? []
        #expect(expectedDiscovery.count == expectedPaths.count)

        await TaskFolderInventory.shared.prepare(folder.path)
        #expect(TaskFolderInventory.shared.isWatchingForTesting(folder.path))
        let served = TaskFolderInventory.shared.servedFromMemoryCountForTesting
        #expect(TaskGeneratedFiles.files(in: folder.path) == expectedPaths)
        #expect(TaskOutputDiscovery.files(in: folder.path) == expectedDiscovery)
        #expect(TaskFolderInventory.shared.servedFromMemoryCountForTesting >= served + 2)

        try Self.write("late", to: folder.appendingPathComponent("late.md"))
        let withLate = TaskOutputDiscovery.files(in: folder.path)
        #expect(withLate.map(\.relativePath).contains("late.md"))
        #expect(TaskGeneratedFiles.files(in: folder.path) == Self.liveWalk(folder).map(\.path))
    }

    @Test("A cancelled reader inside a fresh walk gets nil, not the walk")
    func cancelledReaderGetsNoFreshWalk() async throws {
        let folder = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Self.seed(folder)
        let fresh = await TaskOutputDiscovery.freshWalk(of: folder.path)
        let inventory = TaskFolderInventory.shared
        TaskFolderInventory.whileReading(fresh) {
            #expect(inventory.entries(in: folder.path, fileManager: .default, isCancelled: { true }) == nil)
            #expect(inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) == Self.liveWalk(folder))
        }
    }

    @Test("A fresh walk a state save overtook is walked again before it is read")
    func overtakenFreshWalkIsWalkedAgain() async throws {
        let folder = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Self.seed(folder)
        let state = folder.appendingPathComponent("current_state.json")
        try Self.write("{}", to: state, atomically: true)
        let fresh = await TaskOutputDiscovery.freshWalk(of: folder.path)
        let inventory = TaskFolderInventory.shared
        func read() -> [TaskGeneratedFileEntry] {
            inventory.entries(in: folder.path, fileManager: .default, isCancelled: { false }) ?? []
        }
        // A file the walk never saw, then a save from a view that did.
        try Self.write("late", to: folder.appendingPathComponent("late.md"))
        let beforeSave = TaskFolderInventory.whileReading(fresh) { read() }
        #expect(!beforeSave.contains { $0.path.hasSuffix("late.md") }, "unsaved: the walk is read as it was taken")
        try Self.write("{\"saved\":1}", to: state, atomically: true)
        #expect(!fresh.isCurrent)
        #expect(TaskFolderInventory.whileReading(fresh) { read() } == Self.liveWalk(folder))
        #expect(fresh.isCurrent, "the reader's own read re-stamps the walk")
        let current = await TaskOutputDiscovery.current(fresh, of: folder.path)
        #expect(current === fresh, "a current walk is kept")
        try Self.write("{\"saved\":2}", to: state, atomically: true)
        #expect(await TaskOutputDiscovery.current(fresh, of: folder.path) !== fresh)
    }
}
