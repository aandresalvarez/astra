import Foundation
import Observation

/// Time for a page that waits. A test has its own, so that it does not wait.
struct TaskPageClock: Sendable {
    /// Seconds that never go back.
    var now: @Sendable () -> TimeInterval
    /// Returns after that many seconds, or at once when its task is cancelled.
    var sleep: @Sendable (TimeInterval) async -> Void

    static let system = TaskPageClock(
        now: { ProcessInfo.processInfo.systemUptime },
        sleep: { seconds in try? await Task.sleep(for: .seconds(seconds)) }
    )
}

/// One page, the task that has it, and what the task asks of it. While the
/// person has the page, the requests of the agent wait here.
///
/// They wait before they count as in flight, so that the person can close the
/// page or take it back meanwhile.
@MainActor
@Observable
final class TaskPageGate {
    /// Below the limit of `astra-browser` for one request, so that the agent
    /// always gets the answer that explains it.
    static let longestWait: TimeInterval = 40

    let owner: ShelfBrowserOwner
    /// The page can be let go without a word when its window is gone.
    @ObservationIgnored private(set) weak var page: ShelfBrowserSession?
    private(set) var use = TaskPageUse()
    private(set) var activity: TaskPageActivity = .reading
    /// How often the person took the page over. A command that began before the
    /// last time ends, also when the page was given back meanwhile: it does not
    /// know what the person changed (`ShelfBrowserPageLease`).
    @ObservationIgnored private(set) var takeovers = 0

    @ObservationIgnored let clock: TaskPageClock
    @ObservationIgnored private var waiting: [UUID: CheckedContinuation<Void, Never>] = [:]
    /// The list of the tasks that wait changes with it.
    @ObservationIgnored var useChanged: (() -> Void)?
    /// The page is torn down.
    @ObservationIgnored var pageClosed: (() -> Void)?

    init(owner: ShelfBrowserOwner, page: ShelfBrowserSession, clock: TaskPageClock) {
        self.owner = owner
        self.page = page
        self.clock = clock
    }

    /// The agent asks several times a second. Only a real change makes the
    /// views run again.
    func change(_ body: (inout TaskPageUse) -> Void) {
        var next = use
        body(&next)
        guard next != use else { return }
        let wasHeld = use.hold
        if next.hold == .person, wasHeld != .person { takeovers += 1 }
        use = next
        // Whoever waited looks again: it can go on, or its run is over.
        if next.hold != wasHeld { letWaitingLook() }
        useChanged?()
    }

    /// A request got in, before it is known whether it has to wait. One that
    /// does not touch the page is no use of it.
    func asked(_ activity: TaskPageActivity?) {
        guard let activity else { return }
        change { $0.asked() }
        if activity != self.activity { self.activity = activity }
    }

    /// The request goes to the page now.
    func served(_ activity: TaskPageActivity?) {
        if activity != nil { change { $0.served() } }
    }

    // MARK: Waiting

    /// When a request that begins to wait now has to be answered.
    func deadline() -> TimeInterval { clock.now() + Self.longestWait }

    /// Returns when the person is done, when something else ended the wait, or
    /// at the deadline. The caller looks at what is true then.
    func wait(until deadline: TimeInterval) async {
        change { $0.held() }
        let seconds = deadline - clock.now()
        guard seconds > 0, !Task.isCancelled else { return }
        let id = UUID()
        let timer = Task { @MainActor [clock, weak self] in
            await clock.sleep(seconds)
            self?.end(id)
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { waiting[id] = $0 }
        } onCancel: {
            Task { @MainActor [weak self] in self?.end(id) }
        }
        timer.cancel()
    }

    func isOver(_ deadline: TimeInterval) -> Bool { clock.now() >= deadline }

    /// How many requests wait now.
    var waitingCount: Int { waiting.count }

    func letWaitingLook() {
        let all = waiting.values
        waiting = [:]
        for continuation in all { continuation.resume() }
    }

    private func end(_ id: UUID) { waiting.removeValue(forKey: id)?.resume() }
}

extension TaskPageActivity {
    /// Nil for a command that does not touch the page.
    init?(_ route: ShelfBrowserBridgeRoute?, body: Data) {
        switch route {
        case nil, .health, .actions, .trace, .benchmark: return nil
        case .navigate, .open, .googleDriveOpen: self = .opening
        case .analyze, .preflight, .snapshot, .readPage, .findControl, .locator, .verifyText, .waitSaved,
             .waitForText, .waitForSelector, .googleDocsFind, .googleDocsReadVisiblePage, .googleDocsReadDocument:
            self = .reading
        case .type, .setValue, .replaceText, .clickControl, .googleFindReplace, .googleDocsInsert,
             .googleDocsReplaceDocument, .act, .click, .doubleClick, .fill, .keypress, .text:
            self = .changing
        case .batch:
            let actions = (try? JSONDecoder().decode(BatchCommand.self, from: body))?.actions ?? []
            let all = actions.compactMap {
                Self(ShelfBrowserBridgeCommandRouter.route(batchAction: $0.normalizedAction), body: Data())
            }
            self = all.contains(.changing) ? .changing : all.contains(.opening) ? .opening : .reading
        }
    }
}
