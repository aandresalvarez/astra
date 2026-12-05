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
            batch = WorkspaceMirrorCaptureBatch(deadline: deadline, previous: state.open,
                earliestStart: { stores[key]?.lastCapture.map { $0 + interval } },
                // Closing blocks an immediate next batch; finishing moves the
                // mark to when the copy and its projections actually ended,
                // so the next copy starts a full interval after this one.
                onClose: { closedAt in stores[key]?.lastCapture = closedAt },
                onFinish: { finishedAt in
                    let closedAt = stores[key]?.lastCapture ?? finishedAt
                    stores[key]?.lastCapture = max(closedAt, finishedAt)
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
    private(set) var isFinished = false
    private var nextMember: Member = 0
    private var members: Set<Member> = []
    private var reserved: Set<Member> = []
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var readers: [ObjectIdentifier: WorkspaceSavedAutoExport] = [:]
    private let onClose: @MainActor (ContinuousClock.Instant) -> Void
    private let onFinish: @MainActor (ContinuousClock.Instant) -> Void
    private let nextAllowed: @MainActor () -> ContinuousClock.Instant?

    /// The store's batch before this one, always closed. Weak: once its
    /// members are gone it has finished or never copied.
    private weak var previous: WorkspaceMirrorCaptureBatch?
    private var finishWaiters: [CheckedContinuation<Void, Never>] = []

    init(deadline: ContinuousClock.Instant, previous: WorkspaceMirrorCaptureBatch?,
         earliestStart: @escaping @MainActor () -> ContinuousClock.Instant?,
         onClose: @escaping @MainActor (ContinuousClock.Instant) -> Void,
         onFinish: @escaping @MainActor (ContinuousClock.Instant) -> Void) {
        self.deadline = deadline
        self.previous = previous
        self.nextAllowed = earliestStart
        self.onClose = onClose
        self.onFinish = onFinish
    }

    /// Called by a member that reached the deadline, before closing: waits
    /// while the previous copy is still running, then returns when the next
    /// copy may start (nil: now). The interval counts from that copy's end.
    func earliestStart() async -> ContinuousClock.Instant? {
        guard !isClosed else { return nil }
        if let previous, !previous.isFinished { await previous.untilFinished() }
        return isClosed ? nil : nextAllowed()
    }

    private func untilFinished() async {
        guard !isFinished else { return }
        await withCheckedContinuation { finishWaiters.append($0) }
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
        guard members.isEmpty, isClosed, !isFinished else { return }
        isFinished = true
        onFinish(.now)
        let waiters = finishWaiters
        finishWaiters = []
        for waiter in waiters { waiter.resume() }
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
