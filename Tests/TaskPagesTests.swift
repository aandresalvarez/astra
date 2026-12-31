import Foundation
import SwiftData
import Testing
@testable import ASTRA

@Suite("Pages of tasks", .serialized)
@MainActor
struct TaskPagesTests {
    // MARK: - Private pages

    @Test("A private page has no address for an agent, and no launch finds it")
    func privatePage() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let page = f.page()
        page.publishBridgeState()
        page.setPresented(true)
        #expect(page.boundOwner == nil && page.bridgeEndpoint == nil && !page.isWebViewLoaded)
        #expect(!f.registry.promptState(for: f.a.taskID, ownerID: f.a.modelID).isTaskBound)
        #expect(f.pages.owner(of: page) == nil && f.pages.owners.isEmpty && f.pages.waits.isEmpty)
        #expect(f.pages.state(of: page, isRunning: true) == .idle)
        // Nothing was given, so there is nothing to answer to, whoever asks.
        f.pages.giveBack(page)
        f.pages.takeOver(page)
        #expect(f.pages.state(of: page, isRunning: true) == .idle && !f.pages.isInUse(page))
        #expect(f.pages.owedMessage(to: f.a) == nil && f.pages.takeOwedMessage(of: f.a) == nil)
    }

    @Test("Taking a page closes its address: nobody listens there any more")
    func takeClosesTheListener() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let page = f.page()
        #expect(f.pages.give(page, to: f.a))
        let held = try await f.tasks.waitForEnvironment(f.tasks.a)
        #expect(try await status(held) == 200)

        f.pages.take(page)

        #expect(page.boundOwner == nil && page.bridgeEndpoint == nil)
        #expect(f.tasks.environment(f.tasks.a).isEmpty)
        #expect(!f.registry.promptState(for: f.a.taskID, ownerID: f.a.modelID).isTaskBound)
        // The port closes a moment later. Until then it only refuses.
        var answers: [Int?] = []
        for _ in 0..<200 {
            let answer = try? await status(held)
            answers.append(answer)
            if answer == nil { break }
        }
        #expect(answers.last == .some(nil))
        #expect(!answers.contains(200))
    }

    @Test("A listener that starts late does not publish a page that is private again")
    func lateListener() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let page = f.page()
        for _ in 0..<20 {
            #expect(f.pages.give(page, to: f.a))
            f.pages.take(page)
        }
        // The last listener is ready when a second page has its address.
        let other = f.page()
        #expect(f.pages.give(other, to: f.b))
        _ = try await f.tasks.waitForEnvironment(f.tasks.b)
        #expect(page.bridgeEndpoint == nil && f.tasks.environment(f.tasks.a).isEmpty)
    }

    // MARK: - Give and move

    @Test("A task gets its page, and a copy of the task with the same number does not")
    func give() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let page = f.page()
        #expect(f.pages.canGive(page, to: f.a))
        #expect(f.pages.give(page, to: f.a) && f.pages.give(page, to: f.a))
        #expect(f.pages.page(of: f.a) === page && f.pages.owner(of: page) == f.a && f.pages.owners == [f.a])
        #expect(f.pages.page(of: f.b) == nil)
        _ = try await f.tasks.waitForEnvironment(f.tasks.a)
        let state = f.registry.promptState(for: f.a.taskID, ownerID: f.a.modelID)
        // It is on without a switch, also when it is empty and off screen.
        #expect(state.isGiven && state.isExposed && !state.isPresented && !state.hasCurrentURL)
        #expect(f.tasks.environment(f.tasks.a)[ShelfBrowserBridgeRegistry.pageVariable] == "1")
        #expect(f.tasks.environment(f.tasks.b).isEmpty)
    }

    @Test("A task has one page: with a second one the first is private")
    func secondPage() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let first = f.page(), second = f.page()
        #expect(f.pages.give(first, to: f.a))
        let old = try await f.tasks.waitForEnvironment(f.tasks.a)
        #expect(f.pages.give(second, to: f.a))
        #expect(first.boundOwner == nil && f.pages.owner(of: first) == nil)
        #expect(f.pages.page(of: f.a) === second && f.pages.owners == [f.a])
        let new = try await f.tasks.waitForEnvironment(f.tasks.a)
        #expect(new["ASTRA_BROWSER_TOKEN"] != old["ASTRA_BROWSER_TOKEN"])
    }

    @Test("A page moves to another task with a new token, and not while its task works in it or waits at it")
    func move() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let (page, run, ask) = try await f.workingPage()
        #expect(!f.pages.canGive(page, to: f.b) && !f.pages.give(page, to: f.b) && f.pages.isInUse(page))
        #expect(f.pages.canGive(page, to: f.a))
        f.pages.takeOver(page)
        #expect(!f.pages.canGive(page, to: f.b) && f.pages.isInUse(page))
        f.pages.giveBack(page)
        f.registry.runEnded(run)
        #expect(!f.pages.isInUse(page))

        #expect(f.pages.give(page, to: f.b))
        #expect(f.pages.page(of: f.a) == nil && f.pages.owner(of: page) == f.b)
        #expect(await ask("GET", "/snapshot").error == "page_gone")
        let next = try await f.tasks.waitForEnvironment(f.tasks.b)
        #expect(next["ASTRA_BROWSER_TOKEN"] != run.token)
        #expect(f.tasks.environment(f.tasks.a).isEmpty)
    }

    @Test("Only an open page can be given")
    func notAPage() throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let session = ShelfBrowserSession(registry: f.registry)
        defer { session.teardown() }
        #expect(!session.isPage && !f.pages.canGive(session, to: f.a) && !f.pages.give(session, to: f.a))
        let closed = f.page()
        closed.teardown()
        #expect(!f.pages.canGive(closed, to: f.a) && !f.pages.give(closed, to: f.a))
        #expect(f.pages.owners.isEmpty)
    }

    @Test("A closed or deleted task leaves its page to the person")
    func forget() throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let page = f.page()
        #expect(f.pages.give(page, to: f.a))
        f.pages.forget(f.b)
        #expect(f.pages.owner(of: page) == f.a)
        f.pages.forget(f.a)
        #expect(f.pages.owner(of: page) == nil && page.boundOwner == nil && !page.isClosed)
        #expect(f.pages.canGive(page, to: f.b))
    }

    @Test("A page that is closed or let go leaves no task behind")
    func closedPage() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let page = f.page()
        #expect(f.pages.give(page, to: f.a))
        page.teardown()
        #expect(f.pages.owners.isEmpty && f.pages.page(of: f.a) == nil)

        // A window that closes lets its pages go without a word.
        weak var lost: ShelfBrowserSession?
        do {
            let page = ShelfBrowserSession(registry: f.registry, pageProfiles: f.profiles)
            #expect(f.pages.give(page, to: f.a))
            lost = page
        }
        #expect(await turns { lost == nil })
        #expect(f.pages.page(of: f.a) == nil && f.pages.owners.isEmpty)
        #expect(f.tasks.environment(f.tasks.a).isEmpty)
    }

    // MARK: - Take during a request

    @Test("Taking a page during a request ends what the request may do, and no task gets the page before it is over")
    func takeDuringRequest() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let (page, _, ask) = try await f.workingPage()
        let command = SuspendedPageCommand()
        var wasCancelled = false, couldAct = true
        page.bridgeCommandHandlerForTesting = { [weak page] _ in
            await command.pause()
            wasCancelled = Task.isCancelled
            couldAct = (try? await page?.evaluateJavaScriptString("1")) != nil
            page?.load(URL(string: "about:blank")!)
            return .json(["secret": "what the page said"])
        }
        let request = Task { await ask("POST", "/click") }
        await command.waitForStart()
        #expect(page.inFlightBridgeRequests == 1)

        f.pages.take(page)

        #expect(f.pages.owner(of: page) == nil && page.boundOwner == nil && f.pages.page(of: f.a) == nil)
        #expect(!f.pages.canGive(page, to: f.b) && !f.pages.give(page, to: f.b))
        #expect(await ask("GET", "/snapshot").error == "page_gone")
        await command.resume()
        let answer = await request.value
        #expect(wasCancelled && !couldAct && !page.isWebViewLoaded)
        #expect(answer.error == "page_gone" && answer.object?["secret"] == nil)
        #expect(page.inFlightBridgeRequests == 0)
        #expect(f.pages.give(page, to: f.b))
    }

    @Test("A request that was let in before the page changed hands does nothing for the next task")
    func queuedRequest() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let (page, run, ask) = try await f.workingPage()
        f.registry.runEnded(run)
        var served = 0
        page.bridgeCommandHandlerForTesting = { _ in served += 1; return .json(["ok": true]) }
        // It is on its way to the main thread while the person acts.
        let queued = Task { await ask("POST", "/click") }
        f.pages.take(page)
        #expect(f.pages.give(page, to: f.b))
        #expect(await queued.value.error == "page_gone")
        #expect(await ask("GET", "/health").error == "page_gone")
        #expect(served == 0)
    }

    @Test("Taking a page over stops the command that runs, also when the person gives it back before it ends",
          arguments: [false, true])
    func takeOverDuringRequest(isGivenBack: Bool) async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let (page, run, ask) = try await f.workingPage()
        let command = SuspendedPageCommand()
        var wasCancelled = true, couldAct = true, couldLoad = true, stopsWaiting = false
        page.bridgeCommandHandlerForTesting = { [weak page] _ in
            await command.pause()
            wasCancelled = Task.isCancelled
            couldAct = (try? await page?.evaluateJavaScriptString("1")) != nil
            page?.load(URL(string: "about:blank")!)
            couldLoad = page?.isWebViewLoaded != false
            stopsWaiting = page?.stopsWaitingForPage == true
            return .json(["ok": true, "secret": "what the page said", "results": [
                ["action": "click", "ok": true, "url": "what the page said"], ["action": "set", "ok": false]
            ]])
        }
        let request = Task { await ask("POST", "/batch") }
        await command.waitForStart()

        f.pages.takeOver(page)
        if isGivenBack { f.pages.giveBack(page) }
        await command.resume()
        let answer = await request.value

        // A step that is on ends. A press without a release would stay in the page.
        #expect(!wasCancelled && !couldAct && !couldLoad && stopsWaiting)
        #expect(answer.statusCode == 409 && answer.error == (isGivenBack ? "person_had_control" : "person_has_control"))
        #expect((answer.object?["message"] as? String)?.contains(TaskPageAnswers.partIsDone) == true)
        #expect(!String(decoding: answer.body, as: UTF8.self).contains("what the page said"))
        let steps = try #require(answer.object?["results"] as? [[String: Any]])
        #expect(steps.compactMap { $0["action"] as? String } == ["click", "set"] && steps.allSatisfy { $0.count == 2 })

        // The next command knows the page as it is now.
        page.bridgeCommandHandlerForTesting = { [weak page] _ in .json(["ok": page?.hasPageLease == true]) }
        f.registry.runEnded(run)
        #expect(f.pages.waits.isEmpty == isGivenBack)
        f.pages.giveBack(page)
        #expect(f.pages.takeOwedMessage(of: f.a) == (isGivenBack ? nil : .control))
        let next = PageCaller(page: page, token: try await f.begin().token)
        #expect(await next("POST", "/click").object?["ok"] as? Bool == true)
    }

    @Test("A caller that hangs up ends its command, in a page and not in the browser of a task")
    func hangUpDuringRequest() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let (page, _, ask) = try await f.workingPage()
        let old = ShelfBrowserSession(registry: f.registry)
        defer { old.teardown() }
        for (session, caller) in [(page, ask), (old, PageCaller(page: old, token: nil))] {
            let command = SuspendedPageCommand()
            var wasCancelled: Bool?
            session.bridgeCommandHandlerForTesting = { _ in
                await command.pause()
                wasCancelled = Task.isCancelled
                return .json(["ok": true])
            }
            let request = Task { await caller("POST", "/click") }
            await command.waitForStart()
            request.cancel()
            await command.resume()
            _ = await request.value
            #expect(wasCancelled == session.isPage)
        }
    }

    // MARK: - Give a page that is busy

    @Test("A command of the person only delays the page: the task gets it when the command ends")
    func giveDuringOwnCommand() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let page = f.page(), before = f.page()
        #expect(f.pages.give(before, to: f.a) && f.pages.give(page, to: f.b))
        let command = SuspendedPageCommand()
        let loading = page.enqueueOwnedOperation { await command.pause() }
        await command.waitForStart()

        // Nobody loses a page before the task can have it.
        #expect(f.pages.canGive(page, to: f.a) && !f.pages.give(page, to: f.a))
        #expect(f.pages.owner(of: page) == f.b && f.pages.page(of: f.a) === before)
        f.pages.giveWhenFree(page, to: f.a)
        #expect(f.pages.nextOwner(of: page) == f.a && f.pages.owner(of: page) == f.b)
        await command.resume()
        await loading.value
        #expect(await turns { f.pages.owner(of: page) == f.a })
        #expect(f.pages.page(of: f.a) === page && f.pages.owner(of: before) == nil && f.pages.nextOwner(of: page) == nil)

        // A page that is free goes at once.
        f.pages.giveWhenFree(before, to: f.b)
        #expect(f.pages.owner(of: before) == f.b && f.pages.nextOwner(of: before) == nil)
    }

    @Test("What the person does later counts more than the promise",
          arguments: ["give", "take", "giveWhenFree", "forget", "another page", "close", "used"])
    func droppedPromise(by reason: String) async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let page = f.page(), other = f.page()
        #expect(f.pages.give(page, to: f.b))
        let run = f.registry.runBegan(of: f.b, runID: UUID(), environment: try await f.tasks.waitForEnvironment(f.tasks.b), pageChanges: .free)
        let command = SuspendedPageCommand()
        let loading = page.enqueueOwnedOperation { await command.pause() }
        await command.waitForStart()
        f.pages.giveWhenFree(page, to: f.a)
        #expect(f.pages.nextOwner(of: page) == f.a)

        var expected: ShelfBrowserOwner? = f.b
        switch reason {
        case "give": #expect(f.pages.give(page, to: f.b))
        case "giveWhenFree": f.pages.giveWhenFree(page, to: f.b)
        case "forget": f.pages.forget(f.a)
        case "another page": f.pages.giveWhenFree(other, to: f.a)
        case "used":
            #expect(await PageCaller(page: page, token: run.token)("GET", "/snapshot").statusCode == 200)
        case "close":
            page.teardown()
            expected = nil
        default:
            f.pages.take(page)
            expected = nil
        }
        await command.resume()
        await loading.value
        _ = await turns { page.inFlightBridgeRequests == 0 }
        #expect(f.pages.owner(of: page) == expected && f.pages.nextOwner(of: page) == nil)
        #expect(f.pages.page(of: f.a) === (reason == "another page" ? other : nil))
    }

    @Test("A page that its old task still leaves goes to the next one when the last request is over")
    func giveWhileLeaving() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let (page, _, ask) = try await f.workingPage()
        // Not while the task uses it.
        f.pages.giveWhenFree(page, to: f.b)
        #expect(f.pages.nextOwner(of: page) == nil)
        let command = SuspendedPageCommand()
        page.bridgeCommandHandlerForTesting = { _ in await command.pause(); return .json(["ok": true]) }
        let request = Task { await ask("POST", "/click") }
        await command.waitForStart()
        f.pages.take(page)
        f.pages.giveWhenFree(page, to: f.b)
        #expect(f.pages.owner(of: page) == nil && f.pages.nextOwner(of: page) == f.b)
        await command.resume()
        #expect(await request.value.error == "page_gone")
        #expect(f.pages.owner(of: page) == f.b && f.pages.nextOwner(of: page) == nil)
        _ = try await f.tasks.waitForEnvironment(f.tasks.b)
        #expect(await ask("GET", "/snapshot").error == "page_gone")
    }

    @Test("Closing a page during a request ends the request and frees the page")
    func closeDuringRequest() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let (page, _, ask) = try await f.workingPage()
        let command = SuspendedPageCommand()
        page.bridgeCommandHandlerForTesting = { _ in await command.pause(); return .json(["cancelled": Task.isCancelled]) }
        let request = Task { await ask("POST", "/click") }
        await command.waitForStart()
        f.pages.take(page)
        page.teardown()
        #expect(f.pages.owners.isEmpty && page.isClosed)
        await command.resume()
        #expect(await request.value.error == "page_gone")
        #expect(page.inFlightBridgeRequests == 0)
    }

    // MARK: - The person uses the page

    @Test("A request waits while the person has the page, and goes on after they give it back")
    func waitAndGoOn() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let (page, _, ask) = try await f.workingPage()
        var served = 0
        page.bridgeCommandHandlerForTesting = { _ in served += 1; return .json(["ok": true]) }
        f.pages.takeOver(page)
        #expect(f.pages.state(of: page, isRunning: true) == .paused && f.pages.waits.isEmpty)
        let request = Task { await ask("POST", "/click") }
        #expect(await turns { page.gate?.waitingCount == 1 })
        // It does not count as running, so the person can still take the page.
        #expect(page.inFlightBridgeRequests == 0 && served == 0)

        f.pages.giveBack(page)

        #expect(await request.value.statusCode == 200)
        #expect(f.pages.owedMessage(to: f.a) == nil)
        #expect(served == 1 && f.pages.state(of: page, isRunning: true) == .working)
        #expect(f.pages.activity(of: page) == .changing)
    }

    @Test("A request that waited long enough is answered with why, and the next one waits its own time")
    func longWait() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let (page, _, ask) = try await f.workingPage()
        var served = 0
        page.bridgeCommandHandlerForTesting = { _ in served += 1; return .json(["ok": true]) }
        f.pages.takeOver(page)
        let first = Task { await ask("POST", "/click") }
        #expect(await turns { f.clock.sleeperCount == 1 })
        f.clock.advance(by: TaskPageGate.longestWait - 1)
        let second = Task { await ask("GET", "/snapshot") }
        #expect(await turns { f.clock.sleeperCount == 2 })
        f.clock.advance(by: 1)
        let answer = await first.value
        #expect(answer.statusCode == 409 && answer.error == "person_has_control")
        #expect((answer.object?["message"] as? String)?.isEmpty == false)
        #expect(page.gate?.waitingCount == 1)
        f.pages.giveBack(page)
        #expect(await second.value.statusCode == 200)
        #expect(served == 1)
    }

    @Test("A look at the bridge does not wait, and does not say where the person is")
    func healthDuringHold() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let (page, _, ask) = try await f.workingPage()
        f.pages.takeOver(page)
        let health = await ask("GET", "/health")
        #expect(health.statusCode == 200)
        #expect(health.object?["waitsFor"] as? String == "person_has_control")
        #expect(health.object?["url"] == nil && health.object?["title"] == nil)
        #expect(await ask("GET", "/actions").statusCode == 200)
    }

    @Test("The page, the run or the caller can go while a request waits, and then it does nothing",
          arguments: ["take", "close", "stop", "move", "hang up"])
    func waitEnds(by reason: String) async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let (page, run, ask) = try await f.workingPage()
        var served = 0
        page.bridgeCommandHandlerForTesting = { _ in served += 1; return .json(["ok": true]) }
        f.pages.takeOver(page)
        let gate = try #require(page.gate)
        let request = Task { await ask("POST", "/click") }
        #expect(await turns { gate.waitingCount == 1 })

        var expected = "page_gone"
        switch reason {
        case "take": f.pages.take(page)
        case "close": page.teardown()
        case "move":
            f.pages.take(page)
            #expect(f.pages.give(page, to: f.b))
        case "stop":
            f.registry.refuseNewRequests(of: f.a)
            expected = "run_stopped"
        default:
            request.cancel()
            expected = "person_has_control"
        }

        #expect(await request.value.error == expected)
        #expect(gate.waitingCount == 0)
        f.pages.giveBack(page)
        #expect(served == 0 && f.pages.waits.isEmpty)
        f.registry.runEnded(run)
        #expect(f.pages.waits.isEmpty)
    }

    @Test("A run that ends while it waits leaves its task waiting, and give back asks for a message")
    func runEndsWhileHeld() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let (page, run, ask) = try await f.workingPage()
        f.pages.takeOver(page)
        let request = Task { await ask("GET", "/snapshot") }
        #expect(await turns { f.clock.sleeperCount == 1 })
        f.clock.advance(by: TaskPageGate.longestWait)
        #expect(await request.value.error == "person_has_control")
        f.registry.runEnded(run)

        let model = try #require(f.a.modelID)
        #expect(f.pages.waits == [model: .control])
        #expect(f.pages.state(of: page, isRunning: false) == .paused && !f.pages.canGive(page, to: f.b))
        #expect(f.pages.owedMessage(to: f.a) == nil)
        f.pages.giveBack(page)
        #expect(f.pages.waits.isEmpty && f.pages.state(of: page, isRunning: false) == .idle)
        #expect(f.pages.owedMessage(to: f.a) == .control && f.pages.owedMessage(to: f.b) == nil)
        #expect(f.pages.takeOwedMessage(of: f.a) == .control && f.pages.takeOwedMessage(of: f.a) == nil)
        f.pages.giveBack(page)
        #expect(f.pages.owedMessage(to: f.a) == nil)
    }

    @Test("A page that is given back while the agent writes its last sentence owes the task a message",
          arguments: ["run ends", "asks again", "take", "forget", "stop", "next run"])
    func givenBackBeforeTheEnd(then next: String) async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let (page, run, ask) = try await f.workingPage()
        f.pages.takeOver(page)
        let request = Task { await ask("GET", "/snapshot") }
        #expect(await turns { f.clock.sleeperCount == 1 })
        f.clock.advance(by: TaskPageGate.longestWait)
        #expect(await request.value.error == "person_has_control")
        f.pages.giveBack(page)
        #expect(f.pages.owedMessage(to: f.a) == .control)
        // A look at the bridge is no sign that the run goes on.
        #expect(await ask("GET", "/health").statusCode == 200)
        #expect(f.pages.owedMessage(to: f.a) == .control)

        switch next {
        case "run ends": f.registry.runEnded(run)
        case "asks again": #expect(await ask("GET", "/snapshot").statusCode == 200)
        case "take": f.pages.take(page)
        case "forget": f.pages.forget(f.a)
        case "stop": f.registry.refuseNewRequests(of: f.a)
        default:
            f.registry.runEnded(run)
            _ = try await f.begin()
        }
        #expect(f.pages.takeOwedMessage(of: f.a) == (next == "run ends" ? .control : nil))
    }

    @Test("The person keeps the page when they write to the task, and the new run waits like the old one")
    func messageWhileTakenOver() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let (page, run, _) = try await f.workingPage()
        f.pages.takeOver(page)
        #expect(await page.holdBeforeNextStep() != nil)
        f.registry.runEnded(run)
        let next = try await f.begin()
        #expect(f.pages.state(of: page, isRunning: true) == .paused)
        let ask = PageCaller(page: page, token: next.token)
        let request = Task { await ask("GET", "/snapshot") }
        #expect(await turns { page.gate?.waitingCount == 1 })
        f.pages.giveBack(page)
        #expect(await request.value.statusCode == 200)
        #expect(f.pages.owedMessage(to: f.a) == nil)
    }

    @Test("Forgetting a task that waits takes it out of the list")
    func forgetWaiting() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let (page, _, _) = try await f.workingPage()
        page.gate?.change { $0.needsSignIn(at: "https://example.org/") }
        #expect(f.pages.waits.count == 1)
        f.pages.forget(f.a)
        #expect(f.pages.waits.isEmpty)
    }

    // MARK: - Sign-in

    @Test("A page that asks for a password stops the task before its next command, once")
    func signIn() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let page = f.page()
        var look = PageSignIn.Look(address: "https://example.org/in?a=1", fields: [.init(type: "password")])
        page.pageLife.signInLookForTesting = { look }
        #expect(f.pages.give(page, to: f.a))
        // Nobody waits for it yet, so it can ask what it wants.
        await page.lookForSignIn()
        #expect(page.gate?.use.hold == nil)
        let run = try await f.begin()
        await page.lookForSignIn()
        #expect(page.gate?.use.hold == nil)

        var served = 0
        page.bridgeCommandHandlerForTesting = { _ in served += 1; return .json(["ok": true]) }
        let ask = PageCaller(page: page, token: run.token)
        let request = Task { await ask("GET", "/snapshot") }
        // The clock can move only when the request sleeps already.
        #expect(await turns { f.clock.sleeperCount == 1 })
        let model = try #require(f.a.modelID)
        #expect(f.pages.state(of: page, isRunning: true) == .signIn && f.pages.waits == [model: .signIn] && served == 0)
        f.clock.advance(by: TaskPageGate.longestWait)
        #expect(await request.value.error == "sign_in_needed")

        // "Continue" counts, also when the page still has the field.
        look.address = "https://example.org/in?a=2"
        f.pages.giveBack(page)
        #expect(f.pages.owedMessage(to: f.a) == .signIn)
        #expect(await ask("GET", "/snapshot").statusCode == 200)
        #expect(served == 1 && f.pages.waits.isEmpty && f.pages.owedMessage(to: f.a) == nil)

        // Another page of the site asks for itself.
        look.address = "https://example.org/admin"
        await page.lookForSignIn()
        #expect(f.pages.state(of: page, isRunning: true) == .signIn)
        // The run did not ask for it, so the task has all it needs.
        f.registry.runEnded(run)
        #expect(f.pages.waits.isEmpty && f.pages.state(of: page, isRunning: false) == .idle)

        // A message of the person starts a new run, and it may ask again.
        let next = try await f.begin()
        #expect(f.pages.waits.isEmpty)
        let again = PageCaller(page: page, token: next.token)
        let waiting = Task { await again("GET", "/snapshot") }
        #expect(await turns { page.gate?.waitingCount == 1 })
        f.pages.take(page)
        #expect(await waiting.value.error == "page_gone")
    }

    @Test("A command that ends at a sign-in says so, because the agent may ask nothing more")
    func signInAfterCommand() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let (page, run, ask) = try await f.workingPage()
        page.bridgeCommandHandlerForTesting = { [weak page] _ in
            page?.pageLife.signInLookForTesting = {
                PageSignIn.Look(address: "https://example.org/in", fields: [.init(type: "password")])
            }
            return .json(["ok": true, "url": "https://example.org/in", "message": "Clicked."])
        }
        let answer = await ask("POST", "/click")
        #expect(answer.statusCode == 200 && answer.object?["ok"] as? Bool == true)
        #expect(answer.object?["url"] as? String == "https://example.org/in" && answer.error == nil)
        #expect(answer.object?["waitsFor"] as? String == "sign_in_needed")
        let message = try #require(answer.object?["message"] as? String)
        #expect(message.hasPrefix("Clicked.") && message.hasSuffix(TaskPageHold.signIn.message))

        f.registry.runEnded(run)
        let model = try #require(f.a.modelID)
        #expect(f.pages.waits == [model: .signIn])
        f.pages.giveBack(page)
        #expect(f.pages.takeOwedMessage(of: f.a) == .signIn)
    }

    @Test("A sign-in page without a secret stops the task only when it does not pass by itself",
          arguments: ["stays", "passes", "loads and passes", "loads on", "goes on in the sign-in", "asks for the password"])
    func passingSignIn(what: String) async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let (page, _, _) = try await f.workingPage()
        var look = PageSignIn.Look(address: "https://accounts.google.com/one", fields: [])
        page.pageLife.signInLookForTesting = { look }
        let looking = Task { await page.lookForSignIn() }
        #expect(await turns { f.clock.sleeperCount == 1 })
        #expect(page.gate?.use.hold == nil)
        switch what {
        case "passes": look.address = "https://example.org/inbox"
        case "loads and passes", "loads on": page.pageLife.isLoadOpen = true
        case "goes on in the sign-in": look.address = "https://accounts.google.com/two"
        case "asks for the password":
            look = PageSignIn.Look(address: "https://accounts.google.com/two", fields: [.init(type: "password")])
        default: break
        }
        f.clock.advance(by: PageSignIn.passingTime)
        // What moves is looked at again, but not without an end.
        let more = ["loads and passes": 1, "loads on": PageSignIn.passingLooks - 1, "goes on in the sign-in": 1][what] ?? 0
        for _ in 0..<more {
            #expect(await turns { f.clock.sleeperCount == 1 })
            #expect(page.gate?.use.hold == nil)
            if what == "loads and passes" {
                page.pageLife.isLoadOpen = false
                look.address = "https://example.org/inbox"
            }
            f.clock.advance(by: PageSignIn.passingTime)
        }
        await looking.value
        #expect(page.gate?.use.hold == (what.hasSuffix("passes") ? nil : .signIn))
    }

    @Test("A message that a task still has to hear is not lost with the page")
    func owedAcrossPages() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let (page, run, ask) = try await f.workingPage()
        f.pages.takeOver(page)
        #expect(await ask("GET", "/health").statusCode == 200)
        f.registry.runEnded(run)
        f.pages.giveBack(page)
        // Another task cannot take it away with the page.
        #expect(!f.pages.canGive(page, to: f.b) && f.pages.owedMessage(to: f.a) == .control)
        // The task gets another page meanwhile.
        let next = f.page()
        #expect(f.pages.give(next, to: f.a))
        #expect(f.pages.owedMessage(to: f.a) == .control)
        #expect(f.pages.takeOwedMessage(of: f.a) == .control)
        #expect(f.pages.canGive(next, to: f.b))
    }

    @Test("A stopped task leaves no list that says it waits")
    func taskStopped() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let (page, run, ask) = try await f.workingPage()
        f.pages.takeOver(page)
        #expect(await ask("GET", "/health").statusCode == 200)
        f.registry.runEnded(run)
        let model = try #require(f.a.modelID)
        #expect(f.pages.waits == [model: .control])
        f.pages.taskStopped(f.a)
        #expect(f.pages.waits.isEmpty && f.pages.owedMessage(to: f.a) == nil)
        #expect(f.pages.owner(of: page) == f.a)
    }

    @Test("A look at the bridge is no use of the page, but it tells the run to wait")
    func bridgeOnly() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let page = f.page()
        #expect(f.pages.give(page, to: f.a))
        let run = try await f.begin()
        let ask = PageCaller(page: page, token: run.token)
        for path in ["/health", "/actions", "/trace"] { #expect(await ask("GET", path).statusCode == 200) }
        #expect(f.pages.state(of: page, isRunning: true) == .idle && !f.pages.isInUse(page))

        f.pages.takeOver(page)
        #expect(await ask("GET", "/health").object?["waitsFor"] as? String == "person_has_control")
        f.registry.runEnded(run)
        f.pages.giveBack(page)
        #expect(f.pages.owedMessage(to: f.a) == .control)
    }

    @Test("Before each step of a long command the page is looked at again")
    func nextStep() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let (page, _, _) = try await f.workingPage()
        #expect(await page.holdBeforeNextStep() == nil)
        f.pages.takeOver(page)
        let held = try #require(await page.holdBeforeNextStep())
        let answer = ShelfBrowserSession.stopped(by: held, after: [["action": "click", "ok": true]])
        #expect(answer["ok"] as? Bool == false && answer["error"] as? String == "person_has_control")
        #expect(answer["stopReason"] as? String == "person_has_control" && answer["stopped"] as? Bool == true)
        #expect((answer["results"] as? [[String: Any]])?.count == 1)
    }

    // MARK: - Runs

    @Test("A run that is on when it gets the page does not know it, the next one does")
    func pageForTheNextMessage() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let run = f.registry.runBegan(of: f.a, runID: UUID(), environment: [:], pageChanges: .free)
        let page = f.page()
        #expect(f.pages.give(page, to: f.a))
        #expect(f.pages.waitsForNextMessage(page, isRunning: true) && !f.pages.waitsForNextMessage(page, isRunning: false))
        #expect(f.pages.state(of: page, isRunning: true) == .idle)
        f.registry.runEnded(run)
        #expect(!f.pages.waitsForNextMessage(page, isRunning: true))
        _ = try await f.begin()
        #expect(!f.pages.waitsForNextMessage(page, isRunning: true))
    }

    @Test("Reading the address of a page for a plan or a preview starts no run")
    func preview() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let page = f.page()
        #expect(f.pages.give(page, to: f.a))
        _ = try await f.tasks.waitForEnvironment(f.tasks.a)
        _ = f.registry.promptContext(for: f.a.taskID, ownerID: f.a.modelID)
        #expect(f.registry.currentRun(of: f.a) == nil)
        #expect(!f.pages.waitsForNextMessage(page, isRunning: true) && f.pages.canGive(page, to: f.b))
    }

    @Test("The token of a run is no longer good when the run is over, and the next run has another")
    func tokenOfAnEndedRun() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let (page, run, ask) = try await f.workingPage()
        f.registry.runEnded(run)
        #expect(await ask("GET", "/snapshot").error == "run_stopped")
        let next = try await f.begin()
        #expect(next.token != run.token && next.sessionID == page.bridgeSessionID)
        #expect(await PageCaller(page: page, token: next.token)("GET", "/snapshot").statusCode == 200)
    }

    @Test("A follow-up that starts before the stopped process is gone keeps its token")
    func followUpDuringStop() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let (page, run, _) = try await f.workingPage()
        f.registry.refuseNewRequests(of: f.a)
        #expect(f.pages.canGive(page, to: f.b))
        let next = try await f.begin()
        f.registry.runEnded(run)
        f.registry.runEnded(run)
        #expect(await PageCaller(page: page, token: next.token)("GET", "/snapshot").statusCode == 200)
        #expect(f.pages.state(of: page, isRunning: true) == .working)
        #expect(f.registry.currentRun(of: f.a) == next)
    }

    @Test("A launch right after the page was given waits for its address")
    func launchWaitsForAddress() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        #expect(f.pages.give(f.page(), to: f.a))
        await f.registry.waitForGivenPage(of: f.a)
        #expect(f.tasks.environment(f.tasks.a)["ASTRA_BROWSER_URL"] != nil)
        // A task without a page starts at once.
        await f.registry.waitForGivenPage(of: f.b)
        #expect(f.tasks.environment(f.tasks.b).isEmpty)
    }

    private func status(_ environment: [String: String]) async throws -> Int {
        let address = try #require(environment["ASTRA_BROWSER_URL"])
        var request = URLRequest(url: try #require(URL(string: address + "/health")))
        request.setValue("Bearer \(environment["ASTRA_BROWSER_TOKEN"] ?? "")", forHTTPHeaderField: "Authorization")
        let (_, response) = try await URLSession.shared.data(for: request)
        return (response as? HTTPURLResponse)?.statusCode ?? 0
    }
}
