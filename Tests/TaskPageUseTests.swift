import Foundation
import Testing
@testable import ASTRA

@Suite("How a task and the person share a page")
struct TaskPageUseTests {
    private let process = UUID(), run = UUID()
    private let signIn = "https://example.org/sign-in?next=/inbox"

    /// A run that has the page and used it.
    private func working() -> TaskPageUse {
        var use = TaskPageUse()
        use.began(process: process, runID: run, knowsPage: true)
        use.asked()
        return use
    }

    @Test("A run works in a page from its first question to its end")
    func workingAndIdle() {
        var use = TaskPageUse()
        #expect(use.state(isRunning: true) == .idle && !use.isInUse)
        use.began(process: process, runID: run, knowsPage: true)
        // It has the page, and may never need it.
        #expect(use.state(isRunning: true) == .idle && !use.isInUse)
        use.asked()
        #expect(use.state(isRunning: true) == .working && use.isInUse)
        #expect(use.state(isRunning: false) == .idle)
        use.ended(process: process)
        #expect(use.state(isRunning: true) == .idle && !use.isInUse && use.wait == nil)
    }

    @Test("A run that began before the task had the page waits for the next message")
    func unknownPage() {
        var use = TaskPageUse()
        #expect(!use.waitsForNextMessage(isRunning: true))
        use.began(process: process, runID: run, knowsPage: false)
        use.asked()
        #expect(use.waitsForNextMessage(isRunning: true) && !use.waitsForNextMessage(isRunning: false))
        #expect(use.state(isRunning: true) == .idle && !use.isInUse)
        use.takeOver()
        #expect(use.hold == nil)
        use.ended(process: process)
        use.began(process: UUID(), runID: UUID(), knowsPage: true)
        #expect(!use.waitsForNextMessage(isRunning: true))
    }

    @Test("Take over holds only a run that is on, and is no surprise in the list of tasks until the run is over")
    func takeOver() {
        var idle = TaskPageUse()
        idle.takeOver()
        #expect(idle.hold == nil)

        var use = working()
        use.takeOver()
        #expect(use.state(isRunning: true) == .paused && use.wait == nil)
        use.held()
        use.ended(process: process)
        #expect(use.state(isRunning: false) == .paused && use.wait == .control && use.isInUse)
    }

    @Test("The task needs a message only when its run ended while it waited")
    func giveBack() {
        var during = working()
        during.takeOver()
        during.held()
        during.giveBack(at: "https://example.org/")
        #expect(during.owedMessage == nil && during.state(isRunning: true) == .working)
        during.ended(process: process)
        #expect(during.owedMessage == nil)

        var after = working()
        after.takeOver()
        after.held()
        after.ended(process: process)
        #expect(after.owedMessage == nil)
        after.giveBack(at: "https://example.org/")
        #expect(after.owedMessage == .control && after.hold == nil && after.wait == nil)
        let first = after.takeOwedMessage(), second = after.takeOwedMessage()
        #expect(first == .control && second == nil)
        after.giveBack(at: "https://example.org/")
        #expect(after.owedMessage == nil)
    }

    /// A run that read that it has to end its turn.
    private func told(_ hold: TaskPageHold = .person) -> TaskPageUse {
        var use = working()
        if hold == .signIn { use.needsSignIn(at: signIn) } else { use.takeOver() }
        use.told()
        return use
    }

    @Test("A run that was told to end gets a message, also when the person is done before it ends")
    func toldToEnd() {
        for (hold, wait) in [(TaskPageHold.person, TaskPageWait.control), (.signIn, .signIn)] {
            var use = told(hold)
            use.giveBack(at: signIn)
            // The run still writes its last sentence.
            #expect(use.owedMessage == wait && use.hold == nil && use.state(isRunning: true) == .working)
            use.ended(process: process)
            // Another task would take the message with the page.
            #expect(use.owedMessage == wait && use.isInUse)
            let message = use.takeOwedMessage()
            #expect(message == wait && use.owedMessage == nil && !use.isInUse)
        }
        var use = working()
        use.told()
        use.takeOver()
        use.giveBack(at: signIn)
        #expect(use.owedMessage == nil)
    }

    @Test("What a told run asks next, a new run and Stop each need no message any more")
    func noMessageAnyMore() {
        var served = told()
        served.giveBack(at: signIn)
        served.served()
        #expect(served.owedMessage == nil)
        served.takeOver()
        served.giveBack(at: signIn)
        #expect(served.owedMessage == nil)

        var next = told()
        next.giveBack(at: signIn)
        next.ended(process: process)
        var second = next
        second.began(process: UUID(), runID: run, knowsPage: true)
        #expect(second.owedMessage == .control)
        next.began(process: UUID(), runID: UUID(), knowsPage: true)
        #expect(next.owedMessage == nil)

        var stopped = told()
        stopped.giveBack(at: signIn)
        stopped.stopped(process: process)
        #expect(stopped.owedMessage == nil)
    }

    /// The process can be over for a while before the task is.
    @Test("A task that the person stops after its process waits for nothing")
    func stoppedLate() {
        for isGivenBack in [false, true] {
            var use = told()
            use.ended(process: process)
            #expect(use.wait != nil)
            if isGivenBack { use.giveBack(at: signIn) }
            use.taskStopped()
            #expect(use.hold == nil && use.wait == nil && use.owedMessage == nil && !use.isInUse)
            use.giveBack(at: signIn)
            #expect(use.owedMessage == nil)
        }
        // With a process that is on, only its own end counts.
        var running = told()
        running.taskStopped()
        #expect(running.hold != nil)
    }

    @Test("While the person has the page once more, the message waits for them")
    func takenOverAgain() {
        var use = told()
        use.giveBack(at: signIn)
        use.takeOver()
        #expect(use.owedMessage == nil)
        use.ended(process: process)
        #expect(use.hold == .person && use.wait == .control)
        use.giveBack(at: signIn)
        #expect(use.owedMessage == .control)
    }

    @Test("A run that ends without a question to the held page leaves nothing to go on with")
    func endWithoutRequest() {
        for isSignIn in [false, true] {
            var use = working()
            if isSignIn { use.needsSignIn(at: signIn) } else { use.takeOver() }
            use.ended(process: process)
            #expect(use.hold == nil && use.wait == nil && !use.isInUse && use.owedMessage == nil)
        }
    }

    @Test("The person has the page until they give it back, whatever they write meanwhile")
    func newRunWhileTakenOver() {
        var use = told()
        use.ended(process: process)
        let next = UUID()
        use.began(process: next, runID: UUID(), knowsPage: true)
        #expect(use.state(isRunning: true) == .paused && use.wait == nil)

        // The old run asked for the page, the new one did not.
        var quiet = use
        quiet.ended(process: next)
        #expect(quiet.hold == nil && quiet.wait == nil)
        var done = use
        done.giveBack(at: signIn)
        #expect(done.owedMessage == nil)

        use.asked()
        use.held()
        use.ended(process: next)
        #expect(use.wait == .control)
    }

    @Test("Stop ends every wait, and the end of the process changes nothing more")
    func stop() {
        for isSignIn in [false, true] {
            var use = working()
            if isSignIn { use.needsSignIn(at: signIn) } else { use.takeOver() }
            use.held()
            #expect(use.hold != nil)
            use.stopped(process: process)
            #expect(use.hold == nil && use.wait == nil && !use.isInUse)
            #expect(!use.mayAskForSignIn(at: signIn))
            use.ended(process: process)
            use.giveBack(at: signIn)
            #expect(use.hold == nil && use.owedMessage == nil)
        }
    }

    @Test("The old process of a task says nothing about the new one")
    func lateEvents() {
        var use = working()
        let next = UUID()
        use.began(process: next, runID: UUID(), knowsPage: true)
        use.asked()
        use.stopped(process: process)
        use.ended(process: process)
        #expect(use.state(isRunning: true) == .working)
    }

    @Test("A new run clears what the last one waited for, a second process of the same run does not")
    func nextRun() {
        var use = working()
        use.needsSignIn(at: signIn)
        use.held()
        use.ended(process: process)
        #expect(use.wait == .signIn)

        var sameRun = use
        sameRun.began(process: UUID(), runID: run, knowsPage: true)
        #expect(sameRun.hold == .signIn)

        use.began(process: UUID(), runID: UUID(), knowsPage: true)
        #expect(use.hold == nil && use.wait == nil)
    }

    @Test("Continue counts for the page in this run, and the next run can ask again")
    func signInOnce() {
        var use = working()
        use.needsSignIn(at: signIn)
        #expect(use.state(isRunning: true) == .signIn && use.wait == .signIn)
        // The person has the page already.
        use.takeOver()
        #expect(use.hold == .signIn)
        use.giveBack(at: "https://example.org/inbox")
        #expect(use.owedMessage == nil)
        #expect(!use.mayAskForSignIn(at: signIn) && !use.mayAskForSignIn(at: "https://example.org/sign-in?next=/other#top"))
        #expect(use.mayAskForSignIn(at: "https://example.org/admin"))
        use.needsSignIn(at: signIn)
        #expect(use.hold == nil)

        use.ended(process: process)
        use.began(process: UUID(), runID: UUID(), knowsPage: true)
        #expect(!use.mayAskForSignIn(at: signIn))
        use.asked()
        #expect(use.mayAskForSignIn(at: signIn))
    }

    @Test("A page with a new address of its own is unknown to the run that is on")
    func lostPage() {
        var use = working()
        use.takeOver()
        use.lostPage()
        #expect(use.hold == nil && !use.isInUse && use.waitsForNextMessage(isRunning: true))

        // A run that was told to wait has nothing else to go on with.
        var waiting = told()
        waiting.lostPage()
        #expect(waiting.hold == .person)
        waiting.ended(process: process)
        waiting.giveBack(at: signIn)
        #expect(waiting.owedMessage == .control)
    }
}

@Suite("What a command does in a page")
struct TaskPageActivityTests {
    private func activity(_ method: String, _ path: String, _ body: String = "") -> TaskPageActivity? {
        TaskPageActivity(ShelfBrowserBridgeCommandRouter.route(method: method, path: path), body: Data(body.utf8))
    }

    @Test("Commands are reading, opening or changing, and a look at the bridge is none")
    func routes() {
        #expect(activity("GET", "/health") == nil && activity("GET", "/actions") == nil && activity("GET", "/trace") == nil)
        #expect(activity("GET", "/unknown") == nil)
        #expect(activity("GET", "/snapshot") == .reading && activity("GET", "/analyze") == .reading)
        #expect(activity("POST", "/navigate") == .opening)
        #expect(activity("POST", "/click") == .changing && activity("POST", "/fill") == .changing)
    }

    @Test("A batch is what its strongest step is")
    func batch() {
        #expect(activity("POST", "/batch", #"{"actions":[{"action":"snapshot"}]}"#) == .reading)
        #expect(activity("POST", "/batch", #"{"actions":[{"action":"snapshot"},{"action":"click"}]}"#) == .changing)
        #expect(activity("POST", "/batch", "nonsense") == .reading)
    }
}
