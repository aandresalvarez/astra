import CoreServices
import Darwin
import Foundation
import os
import ASTRACore

/// The one owner of what a task folder holds.
///
/// Every full walk of a task folder — the capsule's discovered files, the
/// files card, deliverable verification at run close, the worker handoff, the
/// fork manifest — ends in the same walk
/// (`TaskGeneratedFileQuerying.entries`) with the same pruning rule:
/// dependency folders are skipped whole, and only files whose relative path
/// is displayable are kept. On a long task that walk lists ~30,000 files and
/// cost 0.6–1.9 s, and one send or one run close asked for it several times,
/// some of them on the main actor.
///
/// This keeps the walk's answer per large folder and keeps it current from
/// the filesystem's own change feed (FSEvents, one stream per folder, one
/// event per file). A file event re-reads that one file and updates the list
/// in place; anything that could change more than that file (a directory or
/// a symlink, dropped events, the root moving, a name it cannot match
/// byte for byte) drops the list, and the next read walks again.
///
/// A read is only answered from memory after a barrier: a file created in a
/// private directory that the folder's own stream also watches, whose event
/// must come back through that stream. One stream delivers in event order, so
/// every change that completed before the read started has been applied by
/// then. Without the barrier a change made a few milliseconds before the read
/// would still be in flight (event delivery takes ~11 ms on this hardware, and
/// a flush alone does not wait for it). The barrier must be on the folder's
/// own stream: two streams are not ordered against each other, and under
/// load a barrier on a stream of its own came back ahead of a folder's
/// earlier change. If the barrier does not pass, the read walks live, as it
/// always did.
///
/// Folders whose walk lists fewer than `minimumWatchedFileCount` files are
/// never watched: their walk costs less than the barrier.
///
/// The barrier orders what FSEvents delivers; it cannot bring back what it
/// does not. Under heavy disk and CPU load the stream was seen to deliver a
/// file's change after a later barrier, or never (a modification date set on
/// a file written moments before produced no event), so a kept list can stay
/// wrong until the next event for that file. So the kept list only serves
/// what is shown (the files card and the like), where a late event costs a
/// moment's delay on screen. Readers whose answer reaches the model or is
/// recorded (the prompt at send, verification and recorded outputs at run
/// close) never read it: they take `freshWalk`, a real walk off the main
/// actor, and read inside `whileReading`, where every read of a folder is
/// that walk or another real one. No event, late or missing, reaches them.
///
/// A file with more than one link changes under every name when written
/// through one, so its events drop the list instead of patching one name.
/// Known limits: a listed file that is also hard-linked from outside the
/// folder, or from a dependency folder inside it (whose events are ignored:
/// package managers hard-link every file there), and modified through that
/// other name changes its modification date without an event the list
/// acts on.
public final class TaskFolderInventory: @unchecked Sendable {
    public static let shared = TaskFolderInventory()

    public let minimumWatchedFileCount: Int
    public let maximumWatchedFolders: Int
    private let smallFolderMemory: TimeInterval
    private let barrierTimeout: TimeInterval
    private let walk: @Sendable (String, FileManager, () -> Bool) -> TaskGeneratedFileWalk?
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let barrier: BarrierDirectory?

    private struct State {
        var folders: [String: WatchedFolder] = [:]
        var clock: UInt64 = 0
        var liveWalks = 0
        var servedFromMemory = 0
        var bypass = false
        /// Folders whose last walk listed fewer files than the threshold, and
        /// when, so `prepare` does not walk them for nothing. Bounded;
        /// cleared when full.
        var knownSmall: [String: Date] = [:]
    }

    private static let knownSmallLimit = 512
    /// Every event re-resolves each link of a kept list.
    static let maximumKeptLinks = 64

    public init(
        minimumWatchedFileCount: Int = 1_000,
        maximumWatchedFolders: Int = 8,
        barrierTimeout: TimeInterval = 2,
        barrierDirectory: URL? = nil,
        smallFolderMemory: TimeInterval = 60,
        walk: (@Sendable (String, FileManager, () -> Bool) -> TaskGeneratedFileWalk?)? = nil
    ) {
        self.minimumWatchedFileCount = minimumWatchedFileCount
        self.maximumWatchedFolders = maximumWatchedFolders
        self.smallFolderMemory = smallFolderMemory
        self.barrierTimeout = barrierTimeout
        self.walk = walk ?? { folder, fileManager, isCancelled in
            TaskGeneratedFileQuerySeam.required.walk(in: folder, fileManager: fileManager, isCancelled: isCancelled)
        }
        barrier = BarrierDirectory(barrierDirectory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-folder-inventory", isDirectory: true))
    }

    deinit {
        let folders = state.withLock { state -> [WatchedFolder] in
            defer { state.folders.removeAll() }
            return Array(state.folders.values)
        }
        folders.forEach { $0.stop() }
    }

    /// The walk's entries for `folder`, from memory when the folder is
    /// watched and current, otherwise walked now. Same contract as
    /// `TaskGeneratedFileQuerying.entries`: sorted by path, nil only when
    /// `isCancelled` said so during a walk.
    public func entries(
        in folder: String,
        fileManager: FileManager,
        isCancelled: () -> Bool
    ) -> [TaskGeneratedFileEntry]? {
        read(folder, fileManager, isCancelled)?.entries
    }

    /// A value worked out from `folder`'s entries, kept beside the list for
    /// as long as the list is unchanged, so a reader that re-derives the
    /// whole list (sorting and classifying ~30,000 paths) pays for it once
    /// per change instead of once per read. `key` must name everything
    /// `build` depends on besides the entries. A walked (unwatched) answer
    /// is derived and not kept.
    public func derived<Value>(
        in folder: String,
        fileManager: FileManager,
        key: String,
        isCancelled: () -> Bool,
        build: ([TaskGeneratedFileEntry]) -> Value?
    ) -> Value? {
        guard let read = read(folder, fileManager, isCancelled) else { return nil }
        // A kept answer costs nothing to serve, but a cancelled reader must
        // still stop: its caller may go on to walk whatever it is handed.
        if isCancelled() { return nil }
        if let fresh = read.fresh {
            return fresh.derived(key: key) { build(read.entries) }
        }
        guard let source = read.source else { return build(read.entries) }
        if let kept = source.derivedValue(key: key, version: read.version) as? Value {
            return kept
        }
        guard let value = build(read.entries) else { return nil }
        source.storeDerived(value, key: key, version: read.version)
        return value
    }

    private struct Read {
        let entries: [TaskGeneratedFileEntry]
        /// The watched folder whose kept list this is; nil for a walk.
        var source: WatchedFolder?
        var version: UInt64 = 0
        /// The fresh walk this was read from, inside `whileReading`.
        var fresh: FreshWalk?
    }

    /// `rewalk` ignores a kept list and walks, then keeps that walk; see
    /// `prepare`.
    private func read(
        _ folder: String,
        _ fileManager: FileManager,
        _ isCancelled: () -> Bool,
        rewalk: Bool = false
    ) -> Read? {
        // Inside `whileReading`, a reader whose answer reaches the model or is
        // recorded: never the kept list, only real walks.
        if fileManager === FileManager.default, !folder.isEmpty, let fresh = Self.currentFreshWalk {
            let root = Self.walkRoot(folder)
            // A cancelled reader gets nil here too, as it would from a walk.
            if let walked = fresh.entries(root) { return isCancelled() ? nil : Read(entries: walked, fresh: fresh) }
            guard let walked = liveWalk(folder, fileManager, isCancelled)?.entries else { return nil }
            fresh.store(walked, root: root)
            return Read(entries: walked, fresh: fresh)
        }
        // An injected file manager may answer differently from the disk the
        // stream watches, so only the default one is ever served from memory.
        guard fileManager === FileManager.default, !folder.isEmpty, let barrier,
              !state.withLock({ $0.bypass }) else {
            return liveWalk(folder, fileManager, isCancelled).map { Read(entries: $0.entries) }
        }
        let root = Self.walkRoot(folder)
        if let retired = touch(root), retired.isRetired {
            // The root moved or went away: a stream on the old path is not
            // trusted to see a folder created again there.
            forget(root)
        }
        if let watched = touch(root) {
            if !rewalk {
                guard watched.passBarrier(barrier, timeout: barrierTimeout) else {
                    return liveWalk(folder, fileManager, isCancelled).map { Read(entries: $0.entries) }
                }
                // The barrier can take milliseconds; a reader cancelled by then
                // gets nil, as a walk it cancelled would give it.
                if isCancelled() { return nil }
                if let kept = watched.currentEntries() {
                    state.withLock { $0.servedFromMemory += 1 }
                    if kept.entries.count < minimumWatchedFileCount {
                        // It shrank: its stream slot is better spent on a large folder.
                        forget(root)
                        rememberSmall(root)
                        return Read(entries: kept.entries)
                    }
                    return Read(entries: kept.entries, source: watched, version: kept.version)
                }
            }
            // Watched, but the list was dropped or is to be walked again:
            // walk with the stream running, then keep the result unless the
            // folder changed in a way the stream cannot patch while the walk
            // ran. A rewalk that cannot be kept drops the old list too, so no
            // later read is served what the rewalk was meant to replace.
            let token = watched.beginBuild()
            guard let walked = liveWalk(folder, fileManager, isCancelled) else {
                watched.abandonBuild(token, droppingListing: rewalk)
                return nil
            }
            // A link can bring a file into the walk without an event under
            // its own name (its target appears), so the kept list carries
            // what each link resolved to and is dropped when that moves. A
            // walk that cannot name its links, or names too many, is not kept.
            // A walk with too many links, or with a link it lists (unverified:
            // its reader checks it every time), can never be kept.
            guard let links = walked.links, links.count <= Self.maximumKeptLinks,
                  walked.entries.allSatisfy(\.isVerified) else {
                // It can never be kept: free its stream slot for a large
                // folder that can, and walk it live for a while.
                watched.abandonBuild(token, droppingListing: rewalk)
                forget(root)
                rememberSmall(root)
                return Read(entries: walked.entries)
            }
            // Before the barrier, so a target that changes after this is
            // either in the build's pending paths or a later event.
            let targets = Dictionary(links.map { ($0, WatchedFolder.linkTarget($0)) }, uniquingKeysWith: { first, _ in first })
            // A link retargeted between the walk passing it and this sample
            // leaves no event: the walk then listed what the sample no
            // longer describes, so it is not kept.
            guard walked.linksSeen.allSatisfy({ watched.agrees($0.value, with: targets[$0.key]) }) else {
                watched.abandonBuild(token, droppingListing: rewalk)
                return Read(entries: walked.entries)
            }
            guard watched.passBarrier(barrier, timeout: barrierTimeout) else {
                watched.abandonBuild(token, droppingListing: rewalk)
                return Read(entries: walked.entries)
            }
            guard let kept = watched.finishBuild(token, walked: walked.entries, links: targets) else {
                return Read(entries: walked.entries)
            }
            return Read(entries: kept.entries, source: watched, version: kept.version)
        }

        // Taken before the walk: the stream started after it replays every
        // event since, so a write the walk met mid-way is still followed.
        let walkStarted = FSEventsGetCurrentEventId()
        guard let walk = liveWalk(folder, fileManager, isCancelled) else { return nil }
        let walked = walk.entries
        // A barrier on another volume is not ordered against the folder's
        // events (each volume keeps its own event journal), so such a folder
        // is walked every time instead.
        // A walk that could never be kept (links it cannot name, too many
        // links, or an entry it could not verify) starts no stream: one
        // would only take a slot from a folder that can be kept.
        let keepable = walk.links.map { $0.count <= Self.maximumKeptLinks } == true && walked.allSatisfy(\.isVerified)
        if keepable, walked.count >= minimumWatchedFileCount, Self.sameVolume(root, barrier.path) {
            // The stream starts after this walk, so this walk is not kept;
            // the next read walks once with the stream running.
            state.withLock { _ = $0.knownSmall.removeValue(forKey: root) }
            startWatching(root, since: walkStarted)
        } else {
            rememberSmall(root)
        }
        return Read(entries: walked)
    }

    /// Walks `folder` again off the calling actor and keeps that walk, so a
    /// synchronous read of the shown list right after is served from memory
    /// and is no older than this call. When the walk matches the kept list,
    /// the values derived from it are kept too. A reader whose answer reaches
    /// the model takes `freshWalk` instead: an event can still be late or
    /// missing after this.
    public func prepare(_ folder: String, isCancelled: @escaping @Sendable () -> Bool = { false }) async {
        guard !folder.isEmpty, !Task.isCancelled, !isCancelled() else { return }
        // A folder seen below the threshold a moment ago is not kept, so
        // walking it here would only repeat the walk its reader does anyway.
        // An older answer is not trusted: an unwatched folder can grow past
        // the threshold with no event, and its reader may be on the main actor.
        let root = Self.walkRoot(folder)
        let skip = state.withLock { state in
            state.folders[root] == nil
                && state.knownSmall[root].map { Date().timeIntervalSince($0) < smallFolderMemory } == true
        }
        if skip { return }
        // The walks run detached, so the caller's cancellation is carried in
        // by hand and polled per entry, like any other walk.
        let taskCancelled = OSAllocatedUnfairLock(initialState: false)
        let stop: @Sendable () -> Bool = { taskCancelled.withLock { $0 } || isCancelled() }
        await withTaskCancellationHandler {
            await Task.detached(priority: .utility) { [self] in
                guard read(folder, .default, stop, rewalk: true) != nil else { return }
                // A first walk of a large folder only starts the stream; the
                // second walk is the one that is kept.
                if let watched = state.withLock({ $0.folders[root] }), !watched.hasEntries {
                    _ = read(folder, .default, stop, rewalk: true)
                }
            }.value
        } onCancel: {
            taskCancelled.withLock { $0 = true }
        }
    }

    /// Real walks of task folders, for one reader whose answer reaches the
    /// model or is recorded. Each folder is walked once per `FreshWalk`; the
    /// values derived from that walk are kept beside it.
    public final class FreshWalk: @unchecked Sendable {
        private let lock = NSLock()
        private var walks: [String: [TaskGeneratedFileEntry]] = [:]
        private var derivedValues: [String: Any] = [:]
        /// The task folder whose `current_state.json` was stamped before the
        /// walk, and that stamp. A prompt build saves that state from what it
        /// reads, so a walk some save has overtaken must not be read.
        private var stateStamp: (folder: String, stamp: TaskContextStateManager.StateFileStamp)?

        public init() {}

        /// Ties this walk to `taskFolder`'s state as `stamp` saw it, taken
        /// before the walk started.
        func stamp(_ stamp: TaskContextStateManager.StateFileStamp, taskFolder: String) {
            lock.lock(); defer { lock.unlock() }
            stateStamp = (taskFolder, stamp)
        }

        /// False once the task's state was saved by anyone after the stamp.
        public var isCurrent: Bool {
            lock.lock(); let stamped = stateStamp; lock.unlock()
            return stamped?.stamp.isCurrent ?? true
        }

        /// Before a read: drops walks a save has overtaken, so the reader walks
        /// for real. After it: the reader's own saves came from this walk, so
        /// they re-stamp it.
        func dropIfOvertaken() {
            lock.lock(); defer { lock.unlock() }
            guard let stamped = stateStamp, !stamped.stamp.isCurrent else { return }
            walks = [:]; derivedValues = [:]
        }

        func restamp() {
            lock.lock(); defer { lock.unlock() }
            guard let folder = stateStamp?.folder else { return }
            stateStamp = (folder, TaskContextStateManager.StateFileStamp(taskFolder: folder))
        }

        func entries(_ root: String) -> [TaskGeneratedFileEntry]? {
            lock.lock(); defer { lock.unlock() }
            return walks[root]
        }

        func store(_ entries: [TaskGeneratedFileEntry], root: String) {
            lock.lock(); defer { lock.unlock() }
            walks[root] = entries
            // Derived values name their folder in their key, but a new walk
            // of any folder must not be answered from an older one.
            derivedValues = [:]
        }

        func derived<Value>(key: String, build: () -> Value?) -> Value? {
            lock.lock()
            if let kept = derivedValues[key] as? Value { lock.unlock(); return kept }
            lock.unlock()
            guard let value = build() else { return nil }
            lock.lock(); derivedValues[key] = value; lock.unlock()
            return value
        }
    }

    @TaskLocal static var currentFreshWalk: FreshWalk?

    /// Walks `folder` for real, off the calling actor, for a reader whose
    /// answer reaches the model or is recorded. Read it inside `whileReading`.
    /// `isCancelled` (or cancelling the calling task) stops the walk; the
    /// reader then finds no walk of the folder and walks it itself.
    /// `deriving` runs after the walk, still off the actor and inside
    /// `whileReading`, so what it derives is kept for the reader.
    public func freshWalk(
        of folder: String,
        isCancelled: @escaping @Sendable () -> Bool = { false },
        deriving: (@Sendable () -> Void)? = nil
    ) async -> FreshWalk {
        let fresh = FreshWalk()
        guard !folder.isEmpty, !Task.isCancelled, !isCancelled() else { return fresh }
        let taskCancelled = OSAllocatedUnfairLock(initialState: false)
        let stop: @Sendable () -> Bool = { taskCancelled.withLock { $0 } || isCancelled() }
        await withTaskCancellationHandler {
            await Task.detached(priority: .utility) { [self] in
                guard let walked = liveWalk(folder, .default, stop)?.entries, !stop() else { return }
                fresh.store(walked, root: Self.walkRoot(folder))
                if let deriving { Self.whileReading(fresh, deriving) }
            }.value
        } onCancel: {
            taskCancelled.withLock { $0 = true }
        }
        return fresh
    }

    /// Runs `body` with every task-folder read in it answered by `fresh`, or
    /// by a real walk of a folder `fresh` has none of; never by a kept list.
    /// A walk the task's state was saved past since is dropped first, so
    /// `body` never derives that state from an older view than the save's.
    public static func whileReading<T>(_ fresh: FreshWalk, _ body: () throws -> T) rethrows -> T {
        fresh.dropIfOvertaken()
        defer { fresh.restamp() }
        return try $currentFreshWalk.withValue(fresh, operation: body)
    }

    /// `whileReading` for an async `body`. A detached task started in `body`
    /// does not inherit `fresh`; hand it on with `whileReading` there.
    public static func whileReadingAsync<T>(
        _ fresh: FreshWalk, _ body: () async throws -> T
    ) async rethrows -> T {
        fresh.dropIfOvertaken()
        defer { fresh.restamp() }
        return try await $currentFreshWalk.withValue(fresh, operation: body)
    }

    /// Stops watching `folder` and forgets its list.
    public func forget(_ folder: String) {
        let watched = state.withLock { $0.folders.removeValue(forKey: Self.walkRoot(folder)) }
        watched?.stop()
    }

    // MARK: - Internals

    private func liveWalk(
        _ folder: String,
        _ fileManager: FileManager,
        _ isCancelled: () -> Bool
    ) -> TaskGeneratedFileWalk? {
        state.withLock { $0.liveWalks += 1 }
        return walk(folder, fileManager, isCancelled)
    }

    /// The root the walk lists under: resolved and standardized, as
    /// `TaskGeneratedFiles.entries` names it.
    static func sameVolume(_ first: String, _ second: String) -> Bool {
        var a = stat(), b = stat()
        return stat(first, &a) == 0 && stat(second, &b) == 0 && a.st_dev == b.st_dev
    }

    static func walkRoot(_ folder: String) -> String {
        URL(fileURLWithPath: folder).resolvingSymlinksInPath().standardizedFileURL.path
    }

    private func touch(_ root: String) -> WatchedFolder? {
        state.withLock { state in
            guard let watched = state.folders[root] else { return nil }
            state.clock += 1
            watched.lastUse = state.clock
            return watched
        }
    }

    private func rememberSmall(_ root: String) {
        state.withLock { state in
            if state.knownSmall.count >= Self.knownSmallLimit { state.knownSmall.removeAll() }
            state.knownSmall[root] = Date()
        }
    }

    private func startWatching(_ root: String, since: FSEventStreamEventId) {
        guard let barrier, let watched = WatchedFolder(walkRoot: root, barrierRoot: barrier.path, since: since) else { return }
        let evicted: [WatchedFolder] = state.withLock { state in
            guard state.folders[root] == nil else { return [watched] }
            state.clock += 1
            watched.lastUse = state.clock
            state.folders[root] = watched
            var evicted: [WatchedFolder] = []
            while state.folders.count > maximumWatchedFolders,
                  let oldest = state.folders.min(by: { $0.value.lastUse < $1.value.lastUse }) {
                state.folders.removeValue(forKey: oldest.key)
                evicted.append(oldest.value)
            }
            return evicted
        }
        evicted.forEach { $0.stop() }
    }

    #if DEBUG
    var liveWalkCountForTesting: Int { state.withLock { $0.liveWalks } }
    /// Every read walks live while set, as before the inventory existed.
    func setBypassForTesting(_ bypass: Bool) { state.withLock { $0.bypass = bypass } }
    var servedFromMemoryCountForTesting: Int { state.withLock { $0.servedFromMemory } }
    func isWatchingForTesting(_ folder: String) -> Bool {
        state.withLock { $0.folders[Self.walkRoot(folder)] != nil }
    }
    /// Replaces the kept list as an event FSEvents never delivered would
    /// leave it: no version change, no event.
    func overwriteKeptListForTesting(_ folder: String, _ entries: [TaskGeneratedFileEntry]) {
        state.withLock { $0.folders[Self.walkRoot(folder)] }?.overwriteListingForTesting(entries)
    }
    static var maximumUnsettledForTesting: Int { WatchedFolder.maximumUnsettled }
    /// After every event the service holds (`hasEntries` does not flush).
    func hasKeptListForTesting(_ folder: String) -> Bool? {
        guard let watched = state.withLock({ $0.folders[Self.walkRoot(folder)] }) else { return nil }
        _ = watched.unsettledCountForTesting
        return watched.hasEntries
    }
    func isRetiredForTesting(_ folder: String) -> Bool? {
        state.withLock { $0.folders[Self.walkRoot(folder)] }?.isRetired
    }
    func unsettledCountForTesting(_ folder: String) -> Int? {
        state.withLock { $0.folders[Self.walkRoot(folder)] }?.unsettledCountForTesting
    }
    /// The hard-linked files followed, after every event the service holds.
    /// `forget` stands for a write that went on with no further event.
    /// Delivers a made-up event, as the stream would.
    func applyEventForTesting(_ folder: String, path: String, flags: UInt32) {
        state.withLock { $0.folders[Self.walkRoot(folder)] }?.applyForTesting(path: path, flags: flags)
    }
    func hardLinksFollowedForTesting(_ folder: String, forgetStamps: Bool = false) -> Int? {
        state.withLock { $0.folders[Self.walkRoot(folder)] }?.hardLinksFollowedForTesting(forgetStamps: forgetStamps)
    }
    #endif
}

// MARK: - One watched folder

/// A folder's list and the stream that keeps it current. Everything mutable
/// is confined to `queue`, which is also where the stream delivers.
private final class WatchedFolder: @unchecked Sendable {
    /// The prefix of every path the walk lists.
    let walkRoot: String
    /// `walkRoot` as the kernel names it (`/var` is `/private/var`), the form
    /// FSEvents reports.
    let realRoot: String
    let queue: DispatchQueue
    /// The barrier directory, watched by this folder's stream too.
    let barrierRoot: String
    private let barrierArrivals = NSCondition()
    /// Barrier names a pass waits for, and those of them that came back.
    private var barrierWaiting: Set<String> = []
    private var barrierArrived: Set<String> = []
    private var stream: FSEventStreamRef?
    /// Held for a whole flush and for `stop()`, so an eviction or `forget`
    /// cannot release the stream while a flush is using it. Never taken on
    /// `queue`: a flush waits for callbacks that run there.
    private let lifecycle = NSLock()
    /// Read under `state` by the inventory's LRU; written there too.
    var lastUse: UInt64 = 0

    // Confined to `queue`.
    private var listing: SortedEntries?
    private var buildToken: UInt64 = 0
    private var building = false
    private var buildInvalidated = false
    private var pendingPaths: Set<String> = []
    private var retired = false
    /// Advances with every change to `listing`; derived values are kept
    /// for one version only.
    private var version: UInt64 = 0
    private var derived: [String: Any] = [:]
    /// Files with a recent event, and when; see `settle`.
    private var unsettled: [String: Date] = [:]
    /// Files with a recent event that the list cannot be patched for (hard
    /// links, whose other names are not known, and names outside ASCII):
    /// what a stat found, and when it last changed. A change drops the list;
    /// see `settleHardLinks`.
    private var hardLinks: [String: (stamp: HardLinkStamp?, last: Date)] = [:]
    /// What each link the kept list's walk met resolved to then.
    private var links: [String: LinkTarget] = [:]
    private var derivedVersion: UInt64 = 0

    /// `since` is an event id from before the walk that decided to watch
    /// this folder; the stream replays what happened from then on.
    init?(walkRoot: String, barrierRoot: String, since: FSEventStreamEventId) {
        guard let real = Self.realPath(walkRoot) else { return nil }
        self.walkRoot = walkRoot
        realRoot = real
        self.barrierRoot = barrierRoot
        queue = DispatchQueue(label: "astra.task-folder-inventory", qos: .utility)
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<WatchedFolder>.fromOpaque(info).retain()
                return info
            },
            release: { info in
                guard let info else { return }
                Unmanaged<WatchedFolder>.fromOpaque(info).release()
            },
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let folder = Unmanaged<WatchedFolder>.fromOpaque(info).takeUnretainedValue()
            let names = unsafeBitCast(paths, to: NSArray.self)
            for index in 0..<count {
                guard let path = names[index] as? String else {
                    folder.dropListing()
                    continue
                }
                folder.apply(path: path, flags: flags[index])
            }
        }
        let createFlags = UInt32(
            kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents |
            kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot
        )
        guard let stream = FSEventStreamCreate(
            nil, callback, &context, [realRoot, barrierRoot] as CFArray,
            since, 0, createFlags
        ) else { return nil }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        self.stream = stream
    }

    func stop() {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        queue.sync {
            guard let stream else { return }
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
            listing = nil
            derived = [:]
        }
    }

    var hasEntries: Bool { queue.sync { listing != nil } }

    #if DEBUG
    func overwriteListingForTesting(_ entries: [TaskGeneratedFileEntry]) {
        queue.sync { if listing != nil { listing = SortedEntries(entries) } }
    }
    /// After every event the service holds, without settling.
    var unsettledCountForTesting: Int {
        flush()
        return queue.sync { unsettled.count }
    }

    func applyForTesting(path: String, flags: UInt32) {
        flush()
        queue.sync { apply(path: path, flags: flags) }
    }

    func hardLinksFollowedForTesting(forgetStamps: Bool) -> Int {
        flush()
        return queue.sync {
            if forgetStamps { for path in hardLinks.keys { hardLinks[path]?.stamp = nil } }
            return hardLinks.count
        }
    }
    #endif

    /// True once the root itself changed; the inventory then stops watching.
    var isRetired: Bool { queue.sync { retired } }

    /// The current list after delivering every event the service holds.
    /// Call only after the inventory's barrier passed.
    func currentEntries() -> (entries: [TaskGeneratedFileEntry], version: UInt64)? {
        flush()
        return queue.sync {
            guard stream != nil, !retired, listing != nil else { return nil }
            guard rootIsReachable else {
                dropListing()
                return nil
            }
            settle()
            // A link's chain can leave the root (an outside link retargeted),
            // and nothing under the root reports that; at most
            // `maximumKeptLinks` re-resolves per read.
            if links.contains(where: { Self.linkTarget($0.key) != $0.value }) {
                dropListing()
                return nil
            }
            guard let listing = self.listing else { return nil }
            return (listing.entries, version)
        }
    }

    func derivedValue(key: String, version: UInt64) -> Any? {
        queue.sync { version == self.version && derivedVersion == version ? derived[key] : nil }
    }

    func storeDerived(_ value: Any, key: String, version: UInt64) {
        queue.sync {
            guard version == self.version else { return }
            if derivedVersion != version {
                derived = [:]
                derivedVersion = version
            }
            derived[key] = value
        }
    }

    func beginBuild() -> UInt64 {
        queue.sync {
            buildToken += 1
            building = true
            buildInvalidated = false
            pendingPaths = []
            return buildToken
        }
    }

    func abandonBuild(_ token: UInt64, droppingListing: Bool = false) {
        queue.sync {
            // Overtaken by a newer build: that one is left to finish, but a
            // rewalk was still asked for because the kept list may be wrong.
            guard token == buildToken else {
                if droppingListing { discardListing() }
                return
            }
            building = false
            pendingPaths = []
            if droppingListing { dropListing() }
        }
    }

    /// Keeps `walked` as the list, with the files that changed while it was
    /// walked re-read, and returns it. Nil when it cannot be kept.
    func finishBuild(
        _ token: UInt64,
        walked: [TaskGeneratedFileEntry],
        links: [String: LinkTarget]
    ) -> (entries: [TaskGeneratedFileEntry], version: UInt64)? {
        flush()
        return queue.sync {
            // Overtaken by a newer build (two preparations of one folder at
            // once): that build is left to finish, and the list it replaces
            // is not handed out meanwhile, as this walk was meant to replace it.
            guard token == buildToken, building else {
                discardListing()
                return nil
            }
            building = false
            defer { pendingPaths = [] }
            // A walk that cannot be kept replaces a kept list all the same:
            // a rewalk is asked for because that list may be wrong.
            // A symlink comes back unverified and must be checked by its
            // reader every time; the stream cannot see its target change.
            guard stream != nil, !retired, !buildInvalidated, rootIsReachable, walked.allSatisfy(\.isVerified) else {
                dropListing()
                return nil
            }
            // A link's target may have changed after the walk passed the
            // link, and what the walk saw of it then is not known.
            guard links.isEmpty || pendingPaths.isEmpty else {
                dropListing()
                return nil
            }
            let previous = listing?.entries
            let previousVersion = version
            // Sampled right after the walk, before the barrier: a target that
            // changed after that is seen as a change by the next event.
            self.links = links
            listing = SortedEntries(walked)
            version += 1
            let now = Date()
            // Every file followed starts a full settle interval from this
            // list: an older event may be past its own while its write,
            // paused through the walk, goes on with no further event.
            for relative in unsettled.keys { unsettled[relative] = now }
            for path in hardLinks.keys { hardLinks[path]?.last = now }
            for relative in pendingPaths.sorted() {
                unsettled[relative] = now
                refresh(relative: relative)
            }
            // Files written shortly before the walk reached them.
            settle()
            guard let listing else { return nil }
            // The usual rewalk finds what the events already said: keep the
            // version, and with it the values derived from the list. No
            // version in between was ever handed out.
            // A link retargeted after the sample, with no event under the
            // folder, would make this walk wrong as it is returned.
            if self.links.contains(where: { Self.linkTarget($0.key) != $0.value }) {
                dropListing()
                return nil
            }
            if listing.entries == previous { version = previousVersion }
            return (listing.entries, version)
        }
    }

    private func flush() {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        guard let stream = queue.sync(execute: { stream }) else { return }
        FSEventStreamFlushSync(stream)
    }

    // MARK: Events (on `queue`)

    /// Recently changed files stay remembered: the next build re-reads them.
    func dropListing() {
        discardListing()
        if building { buildInvalidated = true }
    }

    /// Drops the kept list without touching a build under way, which walks
    /// the folder for itself.
    private func discardListing() {
        if listing != nil { version += 1 }
        listing = nil
        links = [:]
    }

    /// Events were lost: a write among them is in no list of recent
    /// changes, and a build after this could keep what it saw mid-write
    /// with no later event to correct it. Retire this stream, as on an
    /// overflow; the next read starts over with a new one.
    private func retireForLostEvents() {
        retired = true
        dropListing()
        unsettled = [:]
        hardLinks = [:]
    }

    private static let droppedFlags = UInt32(
        kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped |
        kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped
    )

    private func noteBarrier(_ name: String) {
        barrierArrivals.lock()
        if barrierWaiting.contains(name) {
            barrierArrived.insert(name)
            barrierArrivals.broadcast()
        }
        barrierArrivals.unlock()
    }

    /// Creates a file in the barrier directory and waits for its event on
    /// this folder's stream: every change to the folder made before this
    /// call has then been applied. Not on `queue`.
    fileprivate func passBarrier(_ barrier: BarrierDirectory, timeout: TimeInterval) -> Bool {
        let name = barrier.nextName()
        let path = barrierRoot + "/" + name
        barrierArrivals.lock()
        barrierWaiting.insert(name)
        barrierArrivals.unlock()
        defer {
            barrierArrivals.lock()
            barrierWaiting.remove(name)
            barrierArrived.remove(name)
            barrierArrivals.unlock()
        }
        let descriptor = open(path, O_CREAT | O_WRONLY | O_EXCL, 0o600)
        guard descriptor >= 0 else { return false }
        close(descriptor)
        defer { unlink(path) }
        let deadline = Date().addingTimeInterval(timeout)
        barrierArrivals.lock()
        defer { barrierArrivals.unlock() }
        while !barrierArrived.contains(name) {
            guard barrierArrivals.wait(until: deadline) else { return barrierArrived.contains(name) }
        }
        return true
    }

    private static let membershipFlags = UInt32(
        kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed
    )

    private static let invalidatingFlags = UInt32(
        kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped |
        kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped |
        kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount
    )

    /// What one event means for the list. Only a plain file event is patched;
    /// everything that could change more than one listed file drops it.
    func apply(path: String, flags: UInt32) {
        if flags & UInt32(kFSEventStreamEventFlagHistoryDone) != 0 { return }
        if path == barrierRoot || path.hasPrefix(barrierRoot + "/") {
            // Lost events in the barrier directory may have been lost here too.
            if flags & Self.droppedFlags != 0 { retireForLostEvents() }
            noteBarrier((path as NSString).lastPathComponent)
            return
        }
        if flags & UInt32(kFSEventStreamEventFlagRootChanged) != 0 { retired = true }
        if flags & Self.droppedFlags != 0 {
            retireForLostEvents()
            return
        }
        if flags & Self.invalidatingFlags != 0 {
            dropListing()
            return
        }
        guard let relative = relativePath(path) else {
            // A file under the root whose name cannot be matched against the
            // list (outside ASCII) is followed by stat, as a hard link is:
            // a write there can outlast its one event too.
            let isPlainFile = flags & UInt32(kFSEventStreamEventFlagItemIsFile) != 0
                && flags & UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemIsSymlink) == 0
            if isPlainFile, path.hasPrefix(realRoot + "/") { follow(byStat: path) }
            dropListing()
            return
        }
        // The root itself is never listed, but a change to its owner or
        // permissions decides whether it can be walked at all.
        if relative.isEmpty {
            let access = UInt32(kFSEventStreamEventFlagItemChangeOwner | kFSEventStreamEventFlagItemInodeMetaMod)
            if flags & access != 0 { dropListing() }
            return
        }
        // The walk never enters a dependency subtree, so nothing in it is
        // ever listed. Every other hidden path is entered and only filtered:
        // a link or folder there can still bring listed files with it.
        // Matched per physical component, as the walk prunes them: a name
        // holding a backslash is one component on macOS.
        if relative.split(separator: "/").contains(where: {
            TaskOutputArtifactPathPolicy.isGeneratedDependencyDirectoryName(String($0))
        }) { return }

        // With no list kept, file events are still remembered (see
        // `settle`): a write that began before the next build walks the file
        // may have no later event to report its end.
        // Checked after the dependency skip: an install there sends many
        // events, and every read re-resolves the links anyway.
        // A link's target can appear, go or change kind with no event under
        // the link's own name.
        // The list is dropped, but a plain file's event is still remembered
        // below, so its write is followed into the next build.
        var dropsList = listing != nil && links.contains(where: { Self.linkTarget($0.key) != $0.value })

        let isFile = flags & UInt32(kFSEventStreamEventFlagItemIsFile) != 0
        let isDirectory = flags & UInt32(kFSEventStreamEventFlagItemIsDir) != 0
        let isSymlink = flags & UInt32(kFSEventStreamEventFlagItemIsSymlink) != 0
        // Another name for the same file changed too, even when this name is
        // hidden and that one is listed.
        let isHardLink = flags & UInt32(kFSEventStreamEventFlagItemIsHardlink | kFSEventStreamEventFlagItemIsLastHardlink) != 0
        if isHardLink, isFile, !isDirectory, !isSymlink {
            // A write can outlast its one event here too; follow the file
            // until it is quiet, as `settle` does for a plain one.
            follow(byStat: realRoot + "/" + relative)
            dropListing()
            return
        }
        guard isFile, !isDirectory, !isSymlink, !isHardLink else {
            dropListing()
            return
        }
        // A plain file the walk filters out is never listed.
        guard TaskOutputArtifactPathPolicy.displayableUserArtifactRelativePath(relative, context: .taskFolder) != nil else {
            if dropsList { dropListing() }
            return
        }
        // Under a root whose path is an alias (`/var` for `/private/var`)
        // the walk does not report a dangling link, so a file appearing or
        // going there may be one's target: walk again.
        if walkRoot != realRoot, flags & Self.membershipFlags != 0 { dropsList = true }
        if building { pendingPaths.insert(relative) }
        // A folder nobody reads never settles; bound what it remembers.
        if unsettled.count >= Self.maximumUnsettled {
            settle()
            if unsettled.count >= Self.maximumUnsettled {
                // Too many to remember, so a later build could not re-read
                // them all. Retire this stream: the next read forgets it and
                // starts over with a new one, as for a folder seen first.
                retired = true
                dropListing()
                unsettled = [:]
                return
            }
        }
        unsettled[relative] = Date()
        if dropsList { dropListing() } else { refresh(relative: relative) }
    }

    /// Re-reads every file whose last event is under `settleTime` old, then
    /// forgets those that have been quiet longer. An event can come while
    /// the write it reports is still going on, and the kernel folds the rest
    /// of that write into the event already sent, so the file read then can
    /// stay wrong with no later event to correct it.
    private func settle() {
        settleHardLinks()
        guard listing != nil, !unsettled.isEmpty else { return }
        let now = Date()
        for (relative, last) in unsettled.sorted(by: { $0.key < $1.key }) {
            let before = version
            refresh(relative: relative)
            if listing == nil { return }
            if version != before {
                // Still changing: a write can outlast its one event, so it
                // is followed until a re-read finds it as it was.
                unsettled[relative] = now
            } else if now.timeIntervalSince(last) > Self.settleTime {
                unsettled.removeValue(forKey: relative)
            }
        }
    }

    private static let settleTime: TimeInterval = 1
    static let maximumUnsettled = 4_096

    /// Starts or restarts following `path` by stat; past the bound, the
    /// stream is retired instead, as for too many unsettled files.
    private func follow(byStat path: String) {
        if hardLinks[path] == nil, hardLinks.count >= Self.maximumUnsettled {
            retired = true
            hardLinks = [:]
        } else {
            hardLinks[path] = (Self.hardLinkStamp(path), Date())
        }
    }

    /// Stats every file followed by stat (see `hardLinks`). One that changed
    /// since the last stat is still being written, under names the list
    /// may hold: the list is dropped, and the file followed until a stat
    /// finds it as it was for longer than `settleTime`.
    private func settleHardLinks() {
        guard listing != nil, !hardLinks.isEmpty else { return }
        let now = Date()
        for (path, tracked) in hardLinks {
            let stamp = Self.hardLinkStamp(path)
            if stamp != tracked.stamp {
                hardLinks[path] = (stamp, now)
                dropListing()
            } else if now.timeIntervalSince(tracked.last) > Self.settleTime {
                hardLinks.removeValue(forKey: path)
            }
        }
    }

    struct HardLinkStamp: Equatable {
        let size: Int64
        let seconds: Int
        let nanoseconds: Int
    }

    static func hardLinkStamp(_ path: String) -> HardLinkStamp? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return HardLinkStamp(size: Int64(info.st_size), seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
    }

    /// Re-reads one file and puts the list in the state a fresh walk would
    /// give for it.
    private func refresh(relative: String) {
        guard listing != nil else { return }
        let walkPath = walkRoot + "/" + relative
        let kernelPath = realRoot + "/" + relative
        switch Self.realPathOutcome(kernelPath) {
        case .missing:
            if listing?.remove(walkPath) == true { version += 1 }
            return
        case .unknown:
            dropListing()
            return
        case .resolved(let resolved):
            // A different spelling (case, Unicode form) or a link on the way:
            // the walk would name this file differently, or not at all.
            guard resolved == kernelPath else {
                dropListing()
                return
            }
        }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        // A fresh URL: no cached resource values.
        guard let values = try? URL(fileURLWithPath: walkPath).resourceValues(forKeys: keys),
              let isDirectory = values.isDirectory, let isSymlink = values.isSymbolicLink else {
            if !FileManager.default.fileExists(atPath: walkPath) {
                if listing?.remove(walkPath) == true { version += 1 }
            } else {
                dropListing()
            }
            return
        }
        guard !isSymlink else {
            dropListing()
            return
        }
        // The walk keeps whatever is not a directory, as it does here.
        if isDirectory {
            dropListing()
            return
        }
        if listing?.upsert(TaskGeneratedFileEntry(verifiedPath: walkPath, modifiedAt: values.contentModificationDate)) == true {
            version += 1
        }
    }

    private func relativePath(_ path: String) -> String? {
        if path == realRoot { return "" }
        guard path.hasPrefix(realRoot + "/") else { return nil }
        let relative = String(path.dropFirst(realRoot.count + 1))
        // Matched byte for byte; a name below the root outside ASCII may be
        // spelled in another Unicode form than the walk's listing.
        guard relative.utf8.allSatisfy({ $0 < 0x80 }) else { return nil }
        return relative
    }

    /// The stream sees only the root and below, not a permission change on
    /// a folder above it, so a kept list is served only while the root can
    /// still be listed.
    private var rootIsReachable: Bool { access(realRoot, R_OK | X_OK) == 0 }

    enum RealPathOutcome { case resolved(String), missing, unknown }

    enum LinkTarget: Equatable { case file(String), directory(String), missing, unknown }

    /// True when what the walk saw of a link is what `now` sampled.
    func agrees(_ seen: TaskGeneratedFileLinkSeen, with now: LinkTarget?) -> Bool {
        let target: String?
        switch now {
        case .file(let path), .directory(let path): target = path
        case .missing, .unknown: target = nil
        case nil: return false
        }
        switch seen {
        case .resolved(let path): return target == path
        case .unresolved: return target == nil
        case .outsideRoot:
            guard let target else { return true }
            return target != realRoot && !target.hasPrefix(realRoot + "/")
        }
    }

    static func linkTarget(_ link: String) -> LinkTarget {
        switch realPathOutcome(link) {
        case .missing: return .missing
        case .unknown: return .unknown
        case .resolved(let target):
            var info = stat()
            guard stat(target, &info) == 0 else { return .unknown }
            return info.st_mode & S_IFMT == S_IFDIR ? .directory(target) : .file(target)
        }
    }

    static func realPathOutcome(_ path: String) -> RealPathOutcome {
        guard let resolved = realpath(path, nil) else {
            return errno == ENOENT || errno == ENOTDIR ? .missing : .unknown
        }
        defer { free(resolved) }
        return .resolved(String(cString: resolved))
    }

    static func realPath(_ path: String) -> String? {
        if case .resolved(let resolved) = realPathOutcome(path) { return resolved }
        return nil
    }
}

/// The walk's list, kept sorted by path the way the walk sorts it.
private struct SortedEntries {
    private(set) var entries: [TaskGeneratedFileEntry]

    init(_ entries: [TaskGeneratedFileEntry]) {
        self.entries = entries
    }

    private func index(of path: String) -> (index: Int, found: Bool) {
        var low = 0
        var high = entries.count
        while low < high {
            let middle = (low + high) / 2
            let candidate = entries[middle].path
            if candidate == path { return (middle, true) }
            if candidate < path { low = middle + 1 } else { high = middle }
        }
        return (low, false)
    }

    /// True when the list changed.
    mutating func upsert(_ entry: TaskGeneratedFileEntry) -> Bool {
        let position = index(of: entry.path)
        if position.found {
            guard entries[position.index] != entry else { return false }
            entries[position.index] = entry
        } else {
            entries.insert(entry, at: position.index)
        }
        return true
    }

    /// True when the list changed.
    mutating func remove(_ path: String) -> Bool {
        let position = index(of: path)
        guard position.found else { return false }
        entries.remove(at: position.index)
        return true
    }
}

// MARK: - Barrier

/// The private directory barrier files are created in, and their names.
/// Every watched folder's stream watches it too; see `passBarrier`.
private final class BarrierDirectory: @unchecked Sendable {
    let path: String
    private let prefix = "\(getpid())-\(UUID().uuidString.prefix(8))-"
    private let counter = OSAllocatedUnfairLock(initialState: UInt64(0))

    init?(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        guard let real = WatchedFolder.realPath(url.path) else { return nil }
        path = real
    }

    func nextName() -> String {
        prefix + String(counter.withLock { value -> UInt64 in
            value += 1
            return value
        })
    }
}
