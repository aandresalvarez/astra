import Foundation
import SwiftData

/// Paces the store copies behind the saved workspace mirror: at most one copy
/// per store per interval, shared by every workspace whose save is waiting.
///
/// Each mirror export reads an immutable SQLite copy of the whole store (see
/// `WorkspaceSavedExportSnapshot`). Copying on every save cost hundreds of MB
/// of disk traffic per minute on a large store. The owner accepted a mirror
/// that trails its saves by up to five minutes, so a save joins the store's
/// open batch and the batch copies once at its deadline. The batch is only a
/// schedule: the pending obligation, its read reservation and the termination
/// drain stay in `WorkspacePersistenceCoordinator`, and explicit or quit-time
/// mirrors bypass the batch entirely.
public enum WorkspaceMirrorCapturePacing {
    /// The interval the running app uses. Tests keep zero (unpaced) unless
    /// they opt in through `$intervalOverride`, so suites never wait on it.
    public static let appInterval: Duration = .seconds(300)

    @MainActor private static var configuredInterval: Duration = .zero
    @TaskLocal static var intervalOverride: Duration?

    /// Called once from the app's launch, never by the test bootstrap.
    @MainActor public static func launchedApp() { configuredInterval = appInterval }

    @MainActor static var interval: Duration { intervalOverride ?? configuredInterval }

    private struct StoreState {
        weak var container: ModelContainer?
        var lastCapture: ContinuousClock.Instant?
        var open: WorkspaceMirrorCaptureBatch?
    }

    @MainActor private static var stores: [ObjectIdentifier: StoreState] = [:]

    /// The batch this save's projection waits for, or nil when pacing is off
    /// or the store has no file to copy. A closed batch has already started
    /// (or finished) its copy, so a later save opens the next one.
    @MainActor static func join(container: ModelContainer,
                                reader: WorkspaceSavedAutoExport) -> (batch: WorkspaceMirrorCaptureBatch, member: Int)? {
        let interval = interval
        guard interval > .zero,
              !container.configurations.allSatisfy(\.isStoredInMemoryOnly) else { return nil }
        stores = stores.filter { $0.value.container != nil }
        let key = ObjectIdentifier(container)
        var state = stores[key].flatMap { $0.container === container ? $0 : nil }
            ?? StoreState(container: container, lastCapture: nil, open: nil)
        let batch: WorkspaceMirrorCaptureBatch
        if let open = state.open, !open.isClosed {
            batch = open
        } else {
            let now = ContinuousClock.now
            let deadline = state.lastCapture.map { max(now, $0 + interval) } ?? now
            batch = WorkspaceMirrorCaptureBatch(deadline: deadline, onClose: { closedAt in
                stores[key]?.lastCapture = closedAt
            })
            state.open = batch
        }
        stores[key] = state
        return (batch, batch.join(reader))
    }
}

/// One scheduled store copy. Members are pending saved-mirror requests; the
/// first member to reach the deadline closes the batch. No member copies until
/// every member still in the batch has reserved its read (or left), so the one
/// copy starts after all of their reservations and can serve each of them.
/// The reader keeps the copy until the last member leaves.
@MainActor
final class WorkspaceMirrorCaptureBatch {
    typealias Member = Int
    let id = UUID()
    let deadline: ContinuousClock.Instant
    private(set) var isClosed = false
    private var nextMember: Member = 0
    private var members: Set<Member> = []
    private var reserved: Set<Member> = []
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var readers: [ObjectIdentifier: WorkspaceSavedAutoExport] = [:]
    private let onClose: @MainActor (ContinuousClock.Instant) -> Void

    init(deadline: ContinuousClock.Instant, onClose: @escaping @MainActor (ContinuousClock.Instant) -> Void) {
        self.deadline = deadline
        self.onClose = onClose
    }

    func join(_ reader: WorkspaceSavedAutoExport) -> Member {
        nextMember += 1
        members.insert(nextMember)
        readers[ObjectIdentifier(reader)] = reader
        return nextMember
    }

    /// Later saves join the next batch. Idempotent.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        onClose(.now)
    }

    /// Returns once every remaining member has reserved its read or left.
    func reservedRead(_ member: Member) async {
        reserved.insert(member)
        guard !releaseIfReserved() else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func leave(_ member: Member) {
        members.remove(member)
        reserved.remove(member)
        releaseIfReserved()
        guard members.isEmpty, isClosed else { return }
        let id = id
        let readers = Array(readers.values)
        self.readers = [:]
        Task { for reader in readers { await reader.discardCapture(batch: id) } }
    }

    @discardableResult
    private func releaseIfReserved() -> Bool {
        guard isClosed, members.isSubset(of: reserved) else { return false }
        let ready = waiters
        waiters = []
        for waiter in ready { waiter.resume() }
        return true
    }
}
