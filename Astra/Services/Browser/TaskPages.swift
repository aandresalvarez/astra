import Foundation
import Observation
import SwiftData
import ASTRAModels

/// What a task does with the page that the person gave it.
enum TaskPageState: Equatable, Sendable {
    /// It can use the page, and does not use it now.
    case idle
    /// Its agent uses the page in the run that is on.
    case working
    /// The person took the page over. The task waits until they give it back.
    case paused
    /// The page asks for a sign-in. The task waits for the person.
    case signIn
}

/// What the agent asked of the page last.
enum TaskPageActivity: Equatable, Sendable {
    case reading
    case opening
    case changing
}

/// Why a task cannot go on without the person.
enum TaskPageWait: Equatable, Sendable {
    case signIn
    /// The run ended while the person had the page.
    case control
}

/// The one page of each task. A page is private until the person gives it to a
/// task, and a task sees no other page.
///
/// One for the whole app: a page belongs to one task, whatever window shows it.
/// It keeps no page alive, and nothing of it is stored: after a new start of
/// the app no task has a page and none waits at one.
@MainActor
@Observable
final class TaskPages {
    static let shared = TaskPages()

    /// The tasks that wait for the person at their page, by the model of the task.
    private(set) var waits: [PersistentIdentifier: TaskPageWait] = [:]

    /// By the page. Owners are compared and never looked up: two equal
    /// identifiers of a task can have different hashes.
    private var gates: [UUID: TaskPageGate] = [:]
    /// Private pages in which the last request of their old task still ends.
    private var leaving: Set<UUID> = []
    /// Pages that a task gets when nothing runs in them any more.
    private var promises: [UUID: ShelfBrowserOwner] = [:]
    @ObservationIgnored private let clock: TaskPageClock
    @ObservationIgnored private var registries: [ShelfBrowserBridgeRegistry] = []

    init(clock: TaskPageClock = .system) { self.clock = clock }

    // MARK: Reading

    func page(of owner: ShelfBrowserOwner) -> ShelfBrowserSession? { gate(of: owner)?.page }

    /// The task that has this page.
    func owner(of page: ShelfBrowserSession) -> ShelfBrowserOwner? { gates[page.bridgeSessionID]?.owner }

    /// Every task that has a page.
    var owners: [ShelfBrowserOwner] { gates.values.filter { $0.page != nil }.map(\.owner) }

    /// `isRunning`: the status of the task says so.
    func state(of page: ShelfBrowserSession, isRunning: Bool) -> TaskPageState {
        gates[page.bridgeSessionID]?.use.state(isRunning: isRunning) ?? .idle
    }

    /// The run that is on began before the task had the page, so it does not
    /// know it. The next message does.
    func waitsForNextMessage(_ page: ShelfBrowserSession, isRunning: Bool) -> Bool {
        gates[page.bridgeSessionID]?.use.waitsForNextMessage(isRunning: isRunning) ?? false
    }

    func activity(of page: ShelfBrowserSession) -> TaskPageActivity {
        gates[page.bridgeSessionID]?.activity ?? .reading
    }

    /// A page can move to another task, but not while a task uses it or waits at
    /// it. A command of the person, such as a start of the controlled browser,
    /// only delays it: use `giveWhenFree`.
    func canGive(_ page: ShelfBrowserSession, to owner: ShelfBrowserOwner) -> Bool {
        guard page.isPage, !page.isClosed, !leaving.contains(page.bridgeSessionID) else { return false }
        if gates[page.bridgeSessionID]?.owner == owner { return true }
        return !isInUse(page) && !page.hasAgentRequest
    }

    /// A run uses the page now, or its task waits at it.
    func isInUse(_ page: ShelfBrowserSession) -> Bool { gates[page.bridgeSessionID]?.use.isInUse ?? false }

    /// The task that gets this page as soon as nothing runs in it.
    func nextOwner(of page: ShelfBrowserSession) -> ShelfBrowserOwner? { promises[page.bridgeSessionID] }

    /// What the task has to hear before it goes on, now that the person is done
    /// at its page. It can be there while the run still writes its last words:
    /// send it when the task takes messages.
    func owedMessage(to owner: ShelfBrowserOwner) -> TaskPageWait? { gate(of: owner)?.use.owedMessage }

    /// The message is on its way. Nil when there is none, or not any more.
    func takeOwedMessage(of owner: ShelfBrowserOwner) -> TaskPageWait? {
        var owed: TaskPageWait?
        gate(of: owner)?.change { owed = $0.takeOwedMessage() }
        return owed
    }

    // MARK: What the person does

    /// Gives the page now, or as soon as what runs in it has ended: a command of
    /// the person, or the last request of the task that had it. Never a page
    /// that another task uses or waits at.
    func giveWhenFree(_ page: ShelfBrowserSession, to owner: ShelfBrowserOwner) {
        let id = page.bridgeSessionID
        guard !give(page, to: owner), page.isPage, !page.isClosed, !isInUse(page) else { return }
        // The task has one page, so the last one that was meant for it counts.
        dropPromises { $1 == owner }
        promises[id] = owner
        page.pageLife.whenFree = { [weak self, weak page] in
            guard let self, let page, let owner = self.promises[id] else { return }
            self.giveWhenFree(page, to: owner)
        }
    }

    /// The page that the task had until now is private again. False when the page
    /// cannot be given now, and then every task keeps the page that it has.
    @discardableResult
    func give(_ page: ShelfBrowserSession, to owner: ShelfBrowserOwner) -> Bool {
        dropPromises { id, _ in id == page.bridgeSessionID }
        guard canGive(page, to: owner) else { return false }
        if self.owner(of: page) == owner {
            dropPromises { $1 == owner }
            return true
        }
        guard page.inFlightBridgeRequests == 0 else { return false }
        let before = self.page(of: owner)
        let owed = owedMessage(to: owner)
        take(page)
        guard page.bindToTask(owner.taskID, ownerID: owner.modelID) else { return false }
        if let before { take(before) }
        dropPromises { $1 == owner }

        let gate = TaskPageGate(owner: owner, page: page, clock: clock)
        let id = page.bridgeSessionID
        gate.useChanged = { [weak self] in self?.updateWaits() }
        gate.pageClosed = { [weak self] in self?.drop(id) }
        gates[id] = gate
        page.gate = gate
        follow(page.bridgeRegistry)
        // A run that is on has its environment already.
        if let run = page.bridgeRegistry.currentRun(of: owner) {
            gate.change { $0.began(process: run.id, runID: run.runID, knowsPage: false) }
        }
        if let owed { gate.change { $0.owes(owed) } }
        page.wake()
        log("given", page: page, owner: owner)
        return true
    }

    /// The page is private again. A run that uses it goes on without it.
    func take(_ page: ShelfBrowserSession) {
        let id = page.bridgeSessionID
        dropPromises { page, _ in page == id }
        guard let owner = page.boundOwner ?? gates[id]?.owner else { return }
        if page.makePrivate(whenAtRest: { [weak self] in self?.leaving.remove(id) }) == false { leaving.insert(id) }
        drop(id)
        page.gate = nil
        log("taken", page: page, owner: owner)
    }

    /// The person uses the page, and what the agent asks waits.
    func takeOver(_ page: ShelfBrowserSession) {
        guard let gate = gates[page.bridgeSessionID] else { return }
        gate.change { $0.takeOver() }
        if gate.use.hold == .person { log("taken_over", page: page, owner: gate.owner) }
    }

    /// "Give back", and "Continue" after a sign-in. A run that waits goes on. One
    /// that ended, or was told to, needs a message (`owedMessage`).
    func giveBack(_ page: ShelfBrowserSession) {
        guard let gate = gates[page.bridgeSessionID], gate.use.hold != nil else { return }
        gate.change { $0.giveBack(at: page.addressNow) }
        log("given_back", page: page, owner: gate.owner)
    }

    /// The person stopped the task, so it does not go on by itself.
    func taskStopped(_ owner: ShelfBrowserOwner) { gate(of: owner)?.change { $0.taskStopped() } }

    /// The task is closed or deleted. Its page stays, and is private.
    func forget(_ owner: ShelfBrowserOwner) {
        dropPromises { $1 == owner }
        if let page = page(of: owner) { take(page) }
    }

    // MARK: The runs of the tasks

    private func gate(of owner: ShelfBrowserOwner) -> TaskPageGate? {
        gates.values.first { $0.owner == owner && $0.page != nil }
    }

    private func follow(_ registry: ShelfBrowserBridgeRegistry) {
        guard !registries.contains(where: { $0 === registry }) else { return }
        registries.append(registry)
        registry.observeRuns { [weak self] event in
            // A launch and the end of a run happen on the main thread. Then the
            // page knows before the next request can come.
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.handle(event) }
            } else {
                Task { @MainActor in self?.handle(event) }
            }
        }
    }

    private func handle(_ event: ShelfBrowserRunEvent) {
        switch event {
        case .began(let run):
            guard let gate = gate(of: run.owner) else { return }
            gate.change {
                $0.began(process: run.id, runID: run.runID, knowsPage: run.sessionID == gate.page?.bridgeSessionID)
            }
        case .stopped(let run):
            guard let gate = gate(of: run.owner) else { return }
            gate.change { $0.stopped(process: run.id) }
            gate.letWaitingLook()
        case .ended(let run):
            guard let gate = gate(of: run.owner) else { return }
            gate.change { $0.ended(process: run.id) }
            gate.letWaitingLook()
        }
    }

    private func dropPromises(where isOver: (UUID, ShelfBrowserOwner) -> Bool) {
        let next = promises.filter { !isOver($0.key, $0.value) }
        if next.count != promises.count { promises = next }
    }

    private func drop(_ id: UUID) {
        guard let gate = gates.removeValue(forKey: id) else { return }
        gate.useChanged = nil
        gate.pageClosed = nil
        gate.letWaitingLook()
        updateWaits()
    }

    private func updateWaits() {
        var next: [PersistentIdentifier: TaskPageWait] = [:]
        for gate in gates.values where gate.page != nil {
            if let model = gate.owner.modelID, let wait = gate.use.wait { next[model] = wait }
        }
        if next != waits { waits = next }
    }

    private func log(_ phase: String, page: ShelfBrowserSession, owner: ShelfBrowserOwner) {
        AppLogger.audit(.shelfBrowserAction, category: "Browser", taskID: owner.taskID, fields: [
            "action": "task_page", "phase": phase, "session_id": page.bridgeSessionID.uuidString,
            "engine": page.engine.rawValue
        ])
    }
}
