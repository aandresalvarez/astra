import Foundation
import Observation
import ASTRAModels
import ASTRAPersistence

/// Finds the files of a workspace by name while a person types.
///
/// It waits for a pause, reads and compares away from the main actor, and shows
/// what the index already knows before it reads the folders again.
@MainActor
@Observable
final class WorkspaceFileFinder {
    nonisolated static let limit = 30

    private(set) var hits: [WorkspaceFileHit] = []
    /// More files match than `hits` shows.
    private(set) var hasMore = false
    /// Whether the answer can still change. "No files match" is only true
    /// when it is false.
    private(set) var isSearching = false
    /// How many files were read when the index stopped at its limit. Nil when it
    /// has all of them.
    private(set) var partialCount: Int?

    /// One read of the folders for all the searches until `clear()`. Typing on
    /// does not start it again: in a large folder it would never finish.
    private struct Reading {
        let places: WorkspaceFilesPlaces
        let task: Task<WorkspaceFileIndexSnapshot, Never>
    }

    /// The words that `hits` answers. The hits of an older text stay on screen
    /// until the next ones come.
    @ObservationIgnored private var answered: [String] = []

    @ObservationIgnored private let source: any WorkspaceFilesSource
    @ObservationIgnored private let pause: Duration
    @ObservationIgnored private var reading: Reading?
    /// What a search can use while the folders are read.
    @ObservationIgnored private var known: (snapshot: WorkspaceFileIndexSnapshot, isFresh: Bool)?
    @ObservationIgnored private var current: Task<Void, Never>?

    init(source: any WorkspaceFilesSource = WorkspaceFilesIndexSource(), pause: Duration = .milliseconds(180)) {
        self.source = source
        self.pause = pause
    }

    func search(_ text: String, in workspace: Workspace) {
        guard workspace.isLive else { return clear() }
        search(text, in: WorkspaceFilesPlaces(of: workspace))
    }

    func search(_ text: String, in places: WorkspaceFilesPlaces) {
        current?.cancel()
        let words = WorkspaceFileSearch.words(in: text)
        guard !words.isEmpty else { return clear() }
        if let reading, reading.places != places { stopReading() }
        set(\.isSearching, true)
        current = Task { [weak self, pause] in
            try? await Task.sleep(for: pause)
            guard !Task.isCancelled else { return }
            await self?.find(words, in: places)
        }
    }

    /// The file that Return opens. Nil while `hits` is the answer to another
    /// text.
    func bestHit(for text: String) -> WorkspaceFileHit? {
        answered == WorkspaceFileSearch.words(in: text) ? hits.first : nil
    }

    /// Ends the search and forgets what it found. The next one reads the
    /// folders again.
    func clear() {
        current?.cancel()
        current = nil
        stopReading()
        answered = []
        show(WorkspaceFileSearch.Result(), partialCount: nil)
        set(\.isSearching, false)
    }

    private func find(_ words: [String], in places: WorkspaceFilesPlaces) async {
        let reading = self.reading ?? startReading(places)
        if known == nil {
            let cached = await source.cachedFiles(in: places)
            guard !Task.isCancelled else { return }
            if known == nil, let cached { known = (cached, false) }
        }
        if let known {
            await show(words, in: known.snapshot)
            guard !Task.isCancelled else { return }
        }
        if known?.isFresh != true {
            let snapshot = await reading.task.value
            guard !Task.isCancelled else { return }
            known = (snapshot, true)
            await show(words, in: snapshot)
            guard !Task.isCancelled else { return }
        }
        set(\.isSearching, false)
    }

    private func stopReading() {
        reading?.task.cancel()
        reading = nil
        known = nil
    }

    private func startReading(_ places: WorkspaceFilesPlaces) -> Reading {
        let source = source
        let new = Reading(places: places, task: Task.detached(priority: .userInitiated) {
            await source.files(in: places)
        })
        reading = new
        return new
    }

    private func show(_ words: [String], in snapshot: WorkspaceFileIndexSnapshot) async {
        let comparing = Task.detached(priority: .userInitiated) {
            (WorkspaceFileSearch.result(for: words, in: snapshot.nodes, roots: snapshot.roots, limit: Self.limit),
             WorkspaceFileSearch.partialCount(of: snapshot))
        }
        let (result, partialCount) = await withTaskCancellationHandler { await comparing.value } onCancel: { comparing.cancel() }
        // An older search must not replace the answer to a newer one.
        guard !Task.isCancelled else { return }
        answered = words
        show(result, partialCount: partialCount)
    }

    private func show(_ result: WorkspaceFileSearch.Result, partialCount: Int?) {
        set(\.hits, result.hits)
        set(\.hasMore, result.hasMore)
        set(\.partialCount, partialCount)
    }

    private func set<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<WorkspaceFileFinder, Value>, _ value: Value) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }
}
