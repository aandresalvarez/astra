import Foundation

/// How a task and the person share one page, as plain values: whether a run
/// uses it, and what the run waits for.
struct TaskPageUse: Equatable {
    /// The process that is on.
    private var process: UUID?
    /// Its run. A second process of the same run goes on where the first was.
    private var runID: UUID?
    /// The process was given the address of this page when it started.
    private var knowsPage = false
    private var hasAsked = false
    private var isStopped = false

    private(set) var hold: TaskPageHold?
    /// A request met the hold. Without one, the end of the run leaves nothing to
    /// go on with.
    private var heldRequest = false
    /// The agent read that it has to end its turn. It does so, also when the
    /// person is done a moment later, unless it asks for the page once more.
    private var isTold = false
    /// The person is done, and only a message lets the task go on.
    private(set) var owedMessage: TaskPageWait?
    private var signInPlace: String?
    /// Where the person pressed "Continue" in this run.
    private var continuedPlaces: Set<String> = []

    // MARK: What the views ask

    func state(isRunning: Bool) -> TaskPageState {
        switch hold {
        case .person: .paused
        case .signIn: .signIn
        case nil: isRunning && isAtWork ? .working : .idle
        }
    }

    func waitsForNextMessage(isRunning: Bool) -> Bool {
        isRunning && process != nil && !isStopped && !knowsPage
    }

    /// Why the task cannot go on without the person. A page that the person
    /// took over while the run is on is no surprise to them.
    var wait: TaskPageWait? {
        switch hold {
        case .signIn: .signIn
        case .person: process == nil ? .control : nil
        case nil: nil
        }
    }

    /// The run that is on has asked something of the page.
    var isAtWork: Bool { canUse && hasAsked }

    /// Another task cannot have the page now.
    var isInUse: Bool { isAtWork || hold != nil || owedMessage != nil }

    private var canUse: Bool { process != nil && knowsPage && !isStopped }

    // MARK: What a run does

    mutating func began(process: UUID, runID: UUID?, knowsPage: Bool) {
        let goesOn = runID != nil && runID == self.runID && !isStopped
        if !goesOn {
            // The page can ask for the sign-in again. But the person has it until
            // they give it back, whatever they write meanwhile.
            let isTakenOver = hold == .person
            self = TaskPageUse()
            if isTakenOver { hold = .person }
        }
        self.process = process
        self.runID = runID
        self.knowsPage = knowsPage
        if !knowsPage { hasAsked = false }
    }

    /// The person stopped it, so it waits for nothing.
    mutating func stopped(process: UUID) {
        guard self.process == process else { return }
        isStopped = true
        clearHold()
        isTold = false
        owedMessage = nil
    }

    mutating func ended(process: UUID) {
        guard self.process == process else { return }
        self.process = nil
        knowsPage = false
        hasAsked = false
        if !heldRequest { clearHold() }
    }

    /// The page has a new address that the run does not know, as after a stop of
    /// the controlled browser. The next message does, so a task that waits for
    /// it still waits.
    mutating func lostPage() {
        let needsMessage = needsMessage
        knowsPage = false
        hasAsked = false
        if !needsMessage { clearHold() }
    }

    mutating func asked() { if canUse { hasAsked = true } }

    /// What was asked got to the page, so the run goes on by itself.
    mutating func served() {
        isTold = false
        owedMessage = nil
    }

    /// What was asked has to wait.
    mutating func held() { if hold != nil { heldRequest = true } }

    /// An answer says that the task goes on when the person is done.
    mutating func told() {
        guard hold != nil else { return }
        heldRequest = true
        isTold = true
    }

    /// The page at this address asks for a sign-in.
    mutating func needsSignIn(at address: String) {
        guard mayAskForSignIn(at: address) else { return }
        begin(.signIn)
        signInPlace = PageSignIn.place(of: address)
    }

    func mayAskForSignIn(at address: String) -> Bool {
        isAtWork && hold == nil && !continuedPlaces.contains(PageSignIn.place(of: address))
    }

    // MARK: What the person does

    /// Only while there is a run to take it from. In a sign-in the person has
    /// the page already.
    mutating func takeOver() {
        guard canUse, hold == nil else { return }
        begin(.person)
    }

    mutating func giveBack(at address: String) {
        guard let hold else { return }
        if hold == .signIn {
            continuedPlaces.insert(PageSignIn.place(of: address))
            if let signInPlace { continuedPlaces.insert(signInPlace) }
        }
        if needsMessage { owedMessage = hold == .signIn ? .signIn : .control }
        clearHold()
    }

    /// The person stopped the task when its process was over already, so it waits
    /// for nothing. A run that is on says it itself (`stopped`).
    mutating func taskStopped() {
        guard process == nil else { return }
        clearHold()
        isTold = false
        owedMessage = nil
    }

    /// The task has this page in place of the one that it waited at.
    mutating func owes(_ message: TaskPageWait) {
        owedMessage = message
        isTold = process != nil
    }

    /// Once: the message is on its way.
    mutating func takeOwedMessage() -> TaskPageWait? {
        guard let owedMessage else { return nil }
        self.owedMessage = nil
        isTold = false
        return owedMessage
    }

    /// The run ended while it waited, or was told to end.
    private var needsMessage: Bool { isTold || (process == nil && heldRequest) }

    private mutating func begin(_ hold: TaskPageHold) {
        self.hold = hold
        // A run that was told to end waits for this one too, and what it is owed
        // comes after it.
        heldRequest = isTold
        owedMessage = nil
    }

    private mutating func clearHold() {
        hold = nil
        heldRequest = false
        signInPlace = nil
    }
}
