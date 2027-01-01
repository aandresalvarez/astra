import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

@Suite("Capability attention")
@MainActor
struct CapabilityAttentionModelTests {
    typealias Fixture = CapabilityAttentionFixture

    /// Signed out of Google Cloud, and checked once.
    private func signedOut(_ workspaces: Workspace..., in fixture: Fixture) async throws -> CapabilityProblem {
        fixture.mac.signOut(of: "gcloud")
        for workspace in workspaces { await fixture.check(workspace) }
        return try #require(fixture.model.problems(in: workspaces[0]).first)
    }

    // MARK: Checks

    @Test("Only what is on in a workspace is checked, and only that can be broken")
    func onlyWhatIsOn() async throws {
        let fixture = try Fixture()
        fixture.mac.signOut(of: "gcloud")
        let without = fixture.workspace(googleCloud: false)
        await fixture.check(without)
        #expect(fixture.model.problems(in: without).isEmpty)
        #expect(fixture.model.isChecked(without.id))
        #expect(fixture.mac.launchCount == 0)

        let with = fixture.workspace()
        await fixture.check(with)
        #expect(fixture.model.problems(in: with).map(\.need) == [.signIn])
        #expect(fixture.model.problem(forCapability: Fixture.googleCloud)?.repairID == "sign-in:gcloud auth login")
        #expect(fixture.model.problems(in: without).isEmpty)
    }

    @Test("The last answer stays while a new check runs, and while one gets no answer")
    func noFlicker() async throws {
        let fixture = try Fixture()
        let workspace = fixture.workspace()
        let problem = try await signedOut(workspace, in: fixture)

        let gate = AttentionGate()
        fixture.waitOutTheCache()
        fixture.mac.hold(at: gate)
        fixture.model.recheck(workspace, isForced: true)
        while await gate.arrivals == 0 { await Task.yield() }
        #expect(fixture.model.problems(in: workspace) == [problem])
        fixture.mac.fail(with: RunResult(outcome: .timedOut, stdout: "", stderr: ""))
        await gate.open()
        await fixture.model.waitForCheck(of: workspace.id)
        #expect(fixture.model.problems(in: workspace) == [problem])
    }

    @Test("Offline, nobody is signed out")
    func offline() async throws {
        let fixture = try Fixture(isOnline: false)
        fixture.mac.signOut(of: "gcloud")
        let workspace = fixture.workspace()
        await fixture.check(workspace)
        #expect(fixture.model.problems(in: workspace).isEmpty)
        #expect(fixture.model.isChecked(workspace.id))
    }

    @Test("Coming back to ASTRA again and again checks once, and what the person changed checks at once")
    func throttle() async throws {
        let fixture = try Fixture()
        let workspace = fixture.workspace()
        fixture.model.appeared(workspace)
        await fixture.model.waitForCheck(of: workspace.id)
        let first = fixture.mac.launchCount
        #expect(first > 0)

        fixture.mac.signOut(of: "gcloud")
        for _ in 0..<5 {
            fixture.model.recheck(workspace)
            await fixture.model.waitForCheck(of: workspace.id)
        }
        #expect(fixture.mac.launchCount == first)
        #expect(fixture.model.problems(in: workspace).isEmpty)

        fixture.waitOutTheCache()
        fixture.model.recheck(workspace)
        await fixture.model.waitForCheck(of: workspace.id)
        #expect(fixture.model.problems(in: workspace).count == 1)

        WorkspaceCapabilityActivation.mutate(workspace) { $0.capabilityIDs = [] }
        fixture.model.recheck(workspace, isForced: true)
        await fixture.model.waitForCheck(of: workspace.id)
        #expect(fixture.model.problems(in: workspace).isEmpty)
    }

    @Test("The list of all capabilities knows about workspaces that nobody opened")
    func everyWorkspace() async throws {
        let fixture = try Fixture()
        fixture.mac.signOut(of: "gcloud")
        let (reports, site) = (fixture.workspace(), fixture.workspace("Example site"))
        let empty = fixture.workspace("Example notes", googleCloud: false)
        #expect(fixture.model.problem(forCapability: Fixture.googleCloud) == nil)

        await fixture.model.checkAll([reports, site, empty])
        #expect(fixture.model.problems(in: reports).map(\.need) == [.signIn])
        #expect(fixture.model.problems(in: site).map(\.need) == [.signIn])
        #expect(fixture.model.isChecked(empty.id))
        #expect(fixture.model.problem(forCapability: Fixture.googleCloud) != nil)
        // The second workspace took the answers of the first one.
        let launches = fixture.mac.launchCount
        await fixture.check(fixture.workspace("Example site 2"))
        #expect(fixture.mac.launchCount == launches)

        // Another visit asks again only when the answers are old.
        fixture.waitOutTheCache()
        await fixture.model.checkAll([reports, site, empty])
        #expect(fixture.mac.launchCount == launches)
        fixture.clock.advance(by: CapabilityAttentionModel.listPause)
        await fixture.model.checkAll([reports, site, empty])
        #expect(fixture.mac.launchCount > launches)
    }

    @Test("An archived workspace is not checked, and its old problem is no notice")
    func archivedWorkspace() async throws {
        let fixture = try Fixture()
        let (reports, old) = (fixture.workspace(), fixture.workspace("Old site"))
        _ = try await signedOut(old, in: fixture)
        #expect(fixture.model.problem(forCapability: Fixture.googleCloud) != nil)

        old.archivedAt = Date()
        #expect(fixture.model.problems(in: old).isEmpty)
        fixture.model.forget(old.id)
        #expect(fixture.model.problem(forCapability: Fixture.googleCloud) == nil)
        #expect(fixture.model.composerNotice(in: old.id) == nil)

        let launches = fixture.mac.launchCount
        fixture.waitOutTheCache()
        fixture.model.appeared(old)
        await fixture.model.checkAll([old])
        fixture.model.recheck(old, isForced: true)
        await fixture.model.waitForCheck(of: old.id)
        #expect(fixture.mac.launchCount == launches)
        #expect(!fixture.model.isChecked(old.id))
        await fixture.model.checkAll([reports, old])
        #expect(fixture.model.isChecked(reports.id) && !fixture.model.isChecked(old.id))

        // Restored, it is checked as before.
        old.archivedAt = nil
        await fixture.check(old)
        #expect(fixture.model.problems(in: old).map(\.need) == [.signIn])
    }

    @Test("A person who leaves the list ends its checks")
    func everyWorkspaceEnds() async throws {
        let fixture = try Fixture()
        let (reports, site) = (fixture.workspace(), fixture.workspace("Example site"))
        let gate = AttentionGate()
        fixture.mac.hold(at: gate)
        let list = Task { await fixture.model.checkAll([reports, site]) }
        while await gate.arrivals == 0 { await Task.yield() }
        list.cancel()
        await gate.open()
        await list.value
        #expect(fixture.model.isChecked(reports.id))
        #expect(!fixture.model.isChecked(site.id))
    }

    @Test("Keys are read away from the main thread, and a locked Keychain is its own problem")
    func lockedKeychain() async throws {
        let fixture = try Fixture()
        let workspace = fixture.workspace(googleCloud: false)
        let connection = fixture.connection()
        ExampleTracker.turnOn(connection, in: workspace)
        await fixture.check(workspace)
        #expect(fixture.model.problems(in: workspace).isEmpty)

        fixture.keys.set(.unavailable, forKey: "TRACKER_TOKEN")
        await fixture.check(workspace)
        #expect(fixture.model.problem(forConnection: connection.id)?.need == .keyUnreadable)

        fixture.keys.set(.missing, forKey: "TRACKER_TOKEN")
        await fixture.check(workspace)
        let missing = try #require(fixture.model.problem(forConnection: connection.id, in: workspace.id))
        #expect(missing.need == .key)
        #expect(missing.fields.map(\.key) == ["TRACKER_TOKEN"])
        #expect(fixture.keys.readsOnMainThread == 0)
        // The capability itself has nothing to repair: its connection has.
        #expect(fixture.model.problem(forCapability: ExampleTracker.id) == nil)
    }

    // MARK: The notice of a workspace

    @Test("Hiding a notice is for one workspace, and only until a task needs it")
    func hide() async throws {
        let fixture = try Fixture()
        let (reports, site) = (fixture.workspace(), fixture.workspace("Example site"))
        let problem = try await signedOut(reports, site, in: fixture)
        fixture.model.hide(problem, in: reports.id)
        #expect(fixture.model.composerNotice(in: reports.id) == nil)
        #expect(fixture.model.composerNotice(in: site.id) == problem)
        // The tab keeps its mark: hidden is not repaired.
        #expect(fixture.model.problems(in: reports) == [problem])

        fixture.stops.onNewStops([CapabilityStopFixture.signIn(at: fixture.clock.now, workspace: reports.id)])
        #expect(fixture.model.composerNotice(in: reports.id) == problem)
    }

    // MARK: Sign in

    @Test("Nothing runs before the person has seen the command")
    func confirmFirst() async throws {
        let fixture = try Fixture()
        let problem = try await signedOut(fixture.workspace(), in: fixture)
        fixture.model.run(problem)
        #expect(fixture.started.isEmpty)
        fixture.model.begin(problem)
        #expect(fixture.model.step(of: problem) == .confirm)
        #expect(fixture.started.isEmpty)
        fixture.model.run(problem)
        #expect(fixture.started == ["gcloud auth login"])
        #expect(fixture.model.step(of: problem) == .checking(isCopied: false))
    }

    @Test("One sign-in makes every workspace well, whatever page is on screen")
    func sharedSignIn() async throws {
        let fixture = try Fixture()
        let (reports, site) = (fixture.workspace(), fixture.workspace("Example site"))
        fixture.model.appeared(reports)
        let problem = try await signedOut(reports, site, in: fixture)
        fixture.model.begin(problem)
        fixture.model.run(problem)
        // The person opens another workspace while the browser is open.
        fixture.model.disappeared(reports)
        fixture.model.appeared(site)
        fixture.mac.signIn(to: "gcloud")

        #expect(await fixture.eventually { fixture.model.step(of: problem).isDone })
        #expect(fixture.model.problems(in: reports).isEmpty)
        #expect(fixture.model.problems(in: site).isEmpty)
        // The notice stays for a moment, to say so.
        #expect(fixture.model.composerNotice(in: site.id)?.repairID == problem.repairID)
        // The cache of the old answer must not bring the problem back.
        await fixture.model.waitForCheck(of: site.id)
        await fixture.check(reports)
        #expect(fixture.model.problems(in: reports).isEmpty)
        #expect(fixture.model.problems(in: site).isEmpty)
    }

    @Test("Works again goes away by itself")
    func repairedNoticeEnds() async throws {
        let fixture = try Fixture(showsRepaired: .milliseconds(5))
        let workspace = fixture.workspace()
        let problem = try await signedOut(workspace, in: fixture)
        fixture.model.begin(problem)
        fixture.model.run(problem)
        fixture.mac.signIn(to: "gcloud")
        #expect(await fixture.eventually {
            fixture.model.problems(in: workspace).isEmpty && fixture.model.composerNotice(in: workspace.id) == nil
        })
        #expect(fixture.model.step(of: problem) == .ask)
    }

    @Test("A check in the middle of a sign-in does not take the notice away")
    func checkDuringSignIn() async throws {
        let fixture = try Fixture()
        let workspace = fixture.workspace()
        let problem = try await signedOut(workspace, in: fixture)
        fixture.model.begin(problem)
        fixture.model.run(problem)
        await fixture.check(workspace)
        #expect(fixture.model.step(of: problem).isChecking)
        #expect(fixture.model.composerNotice(in: workspace.id) == problem)
    }

    @Test("Cancel ends the wait, and the button is back")
    func cancel() async throws {
        let fixture = try Fixture()
        let workspace = fixture.workspace()
        let problem = try await signedOut(workspace, in: fixture)
        fixture.model.begin(problem)
        fixture.model.run(problem)
        fixture.model.cancel(problem)
        #expect(fixture.model.step(of: problem) == .ask)
        fixture.mac.signIn(to: "gcloud")
        for _ in 0..<50 { await Task.yield() }
        #expect(fixture.model.step(of: problem) == .ask)
        #expect(fixture.model.problems(in: workspace) == [problem])
    }

    @Test("A command that cannot start says so, and one that was copied says that")
    func notStarted() async throws {
        let fixture = try Fixture()
        let problem = try await signedOut(fixture.workspace(), in: fixture)
        fixture.outcome = .refused
        fixture.model.begin(problem)
        fixture.model.run(problem)
        #expect(fixture.model.step(of: problem) == .failed(.notStarted))

        fixture.outcome = .copied
        fixture.model.begin(problem)
        fixture.model.run(problem)
        #expect(fixture.model.step(of: problem) == .checking(isCopied: true))
    }

    @Test("A missing program is repaired from its page, and then the sign-in is asked for")
    func missingProgram() async throws {
        let fixture = try Fixture()
        fixture.mac.uninstall("gcloud")
        fixture.mac.signOut(of: "gcloud")
        let workspace = fixture.workspace()
        await fixture.check(workspace)
        let problem = try #require(fixture.model.problems(in: workspace).first)
        #expect(problem.need == .program)
        #expect(problem.repairID == "program:gcloud")
        #expect(fixture.model.problems(in: workspace).count == 1)

        fixture.mac.install("gcloud")
        fixture.waitOutTheCache()
        await fixture.check(workspace)
        #expect(fixture.model.problems(in: workspace).map(\.need) == [.signIn])
    }

    // MARK: Keys

    /// A connection in two workspaces, whose key is not there.
    private func missingKey(in fixture: Fixture) async throws -> (CapabilityProblem, [Workspace]) {
        let workspaces = [fixture.workspace(googleCloud: false), fixture.workspace("Example site", googleCloud: false)]
        let connection = fixture.connection()
        fixture.keys.set(.missing, forKey: "TRACKER_TOKEN")
        for workspace in workspaces {
            ExampleTracker.turnOn(connection, in: workspace)
            await fixture.check(workspace)
        }
        return (try #require(fixture.model.problem(forConnection: connection.id)), workspaces)
    }

    @Test("A connection that is off in a workspace needs nothing there, and still does where it is on")
    func connectionThatIsOff() async throws {
        let fixture = try Fixture()
        let (problem, workspaces) = try await missingKey(in: fixture)
        let connection = try #require(problem.connectionID)

        ConnectionSwitch.setOff(true, accountID: connection, in: workspaces[0])
        for workspace in workspaces { await fixture.check(workspace) }
        #expect(fixture.model.problems(in: workspaces[0]).isEmpty)
        #expect(fixture.model.problem(forConnection: connection, in: workspaces[1].id) == problem)

        ConnectionSwitch.setOff(false, accountID: connection, in: workspaces[0])
        await fixture.check(workspaces[0])
        #expect(fixture.model.problems(in: workspaces[0]) == [problem])
    }

    @Test("One new key repairs the connection in every workspace")
    func newKey() async throws {
        let fixture = try Fixture()
        let (problem, workspaces) = try await missingKey(in: fixture)
        #expect(workspaces.allSatisfy { fixture.model.problems(in: $0).count == 1 })
        fixture.model.begin(problem)
        #expect(fixture.model.step(of: problem) == .confirm)
        fixture.keys.set(.value("example"), forKey: "TRACKER_TOKEN")
        #expect(fixture.save("example", for: problem) == nil)
        #expect(fixture.saved == [["TRACKER_TOKEN": "example"]])
        #expect(await fixture.eventually { fixture.model.step(of: problem) == .done(unchecked: nil) })
        #expect(workspaces.allSatisfy { fixture.model.problems(in: $0).isEmpty })
    }

    @Test("A refused key says so and stays a problem, also for the task that it stopped")
    func refusedKey() async throws {
        let fixture = try Fixture()
        let (problem, workspaces) = try await missingKey(in: fixture)
        let task = try await fixture.stoppedTask(by: problem, in: workspaces[0])
        fixture.keys.set(.value("example"), forKey: "TRACKER_TOKEN")
        fixture.service = .keyRefused
        fixture.model.begin(problem)
        #expect(fixture.save("example", for: problem) == nil)
        #expect(await fixture.eventually { fixture.model.step(of: problem) == .failed(.keyRefused) })
        // The key is in the Keychain now, and it is still the wrong one.
        await fixture.check(workspaces[0])
        #expect(fixture.model.problems(in: workspaces[0]).map(\.need) == [.key])
        let stop = try #require(fixture.stops[task])
        #expect(!stop.isRepaired)
        #expect(!stop.hasNewKey)
        guard case .problem = fixture.model.notice(for: stop) else {
            Issue.record("The task does not say that the key is refused")
            return
        }
    }

    @Test("A saved key that nobody could check is no problem, and is not said to work", arguments: [
        CapabilityConnectionCheck.Result.noAnswer, .serviceError, .addressProblem, .notCheckable
    ])
    func uncheckedKey(result: CapabilityConnectionCheck.Result) async throws {
        let fixture = try Fixture()
        let (problem, workspaces) = try await missingKey(in: fixture)
        let task = try await fixture.stoppedTask(by: problem, in: workspaces[0])
        fixture.keys.set(.value("example"), forKey: "TRACKER_TOKEN")
        fixture.clock.advance(by: 1)
        fixture.service = result
        fixture.model.begin(problem)
        #expect(fixture.save("example", for: problem) == nil)
        let sentence = CapabilityConnectionCheck(result: result, date: fixture.clock.now).sentence
        #expect(await fixture.eventually { fixture.model.step(of: problem) == .done(unchecked: sentence) })
        #expect(workspaces.allSatisfy { fixture.model.problems(in: $0).isEmpty })

        // The next check of the workspace finds the key, and knows no more.
        for _ in 0..<2 {
            let stop = try #require(fixture.stops[task])
            #expect(!stop.isRepaired)
            #expect(stop.hasNewKey)
            #expect(fixture.model.notice(for: stop) == .canTryAgain)
            await fixture.check(workspaces[0])
        }

        fixture.service = .works
        await fixture.model.opened(try #require(fixture.stops[task]), modelContext: fixture.context)
        let checked = try #require(fixture.stops[task])
        #expect(fixture.model.notice(for: checked) == .works(name: "Example tickets"))
        await fixture.check(workspaces[0])
        #expect(fixture.stops[task]?.isRepaired == true)
    }

    @Test("An answer about a key or an address that another window replaced meanwhile repairs nothing", arguments: [
        CapabilityConnectionCheck.Result.keyRefused, .noAnswer
    ], [false, true])
    func replacedMeanwhile(result: CapabilityConnectionCheck.Result, isAddress: Bool) async throws {
        let fixture = try Fixture()
        let (problem, workspaces) = try await missingKey(in: fixture)
        let task = try await fixture.stoppedTask(by: problem, in: workspaces[0])
        let connection = try PluginOperations.account(try #require(problem.connectionID), in: fixture.context)
        fixture.keys.set(.value("example"), forKey: "TRACKER_TOKEN")
        fixture.meanwhile = {
            if isAddress { connection.baseURL = "https://support.example.org" } else { fixture.replaceKey(of: connection) }
            fixture.service = result
        }
        fixture.model.begin(problem)
        #expect(fixture.save("example", for: problem) == nil)
        // The first answer was "works". The button is back, and the service
        // was asked about what is there now.
        #expect(await fixture.eventually { fixture.serviceCalls == 2 && fixture.model.step(of: problem) == .ask })
        await fixture.check(workspaces[0])
        let stop = try #require(fixture.stops[task])
        #expect(!stop.isRepaired)
        #expect(stop.hasNewKey == (result == .noAnswer))
        #expect(fixture.model.problems(in: workspaces[0]).map(\.need) == (result == .noAnswer ? [] : [.key]))
    }

    @Test("A key that could not be saved is not checked; the form stays with the reason, and no text has the key")
    func notSaved() async throws {
        let fixture = try Fixture()
        let (problem, _) = try await missingKey(in: fixture)
        fixture.savingFails = true
        fixture.model.begin(problem)
        let sentence = try #require(fixture.save("example-secret", for: problem))
        #expect(!sentence.isEmpty)
        #expect(!sentence.contains("example-secret"))
        #expect(fixture.model.step(of: problem) == .confirm)
        #expect(fixture.serviceCalls == 0)

        fixture.savingFails = false
        #expect(fixture.save("example-secret", for: problem) == nil)
        #expect(fixture.model.step(of: problem).isChecking)
        #expect(await fixture.eventually { fixture.model.step(of: problem).isDone })
    }

    @Test("The page of a connection can say that its key is refused, or that it works")
    func checkedElsewhere() async throws {
        let fixture = try Fixture()
        let workspace = fixture.workspace(googleCloud: false)
        let connection = fixture.connection()
        ExampleTracker.turnOn(connection, in: workspace)
        await fixture.check(workspace)
        fixture.model.connectionChecked(connection.id, needsKey: true)
        #expect(fixture.model.problem(forConnection: connection.id)?.need == .key)
        // The key is in the Keychain, so only the refusal can be known.
        await fixture.check(workspace)
        #expect(fixture.model.problem(forConnection: connection.id)?.need == .key)
        fixture.model.connectionChecked(connection.id, needsKey: false)
        #expect(fixture.model.problem(forConnection: connection.id) == nil)
    }

    @Test("A Keychain that opens again is repaired without a new key")
    func unlocked() async throws {
        let fixture = try Fixture()
        let workspace = fixture.workspace(googleCloud: false)
        let connection = fixture.connection()
        ExampleTracker.turnOn(connection, in: workspace)
        fixture.keys.set(.unavailable, forKey: "TRACKER_TOKEN")
        await fixture.check(workspace)
        let problem = try #require(fixture.model.problem(forConnection: connection.id))

        fixture.model.begin(problem)
        #expect(await fixture.eventually { fixture.model.step(of: problem) == .failed(.stillBroken) })
        fixture.keys.set(.value("example"), forKey: "TRACKER_TOKEN")
        fixture.model.cancel(problem)
        fixture.model.begin(problem)
        #expect(await fixture.eventually { fixture.model.step(of: problem).isDone })
        #expect(fixture.model.problems(in: workspace).isEmpty)
        #expect(fixture.saved.isEmpty)
    }

    // MARK: The notice of a task

    @Test("A stopped task names what to repair, and after the repair it can be resumed")
    func taskNotice() async throws {
        let fixture = try Fixture()
        let workspace = fixture.workspace()
        let stop = CapabilityStopFixture.signIn(at: fixture.clock.now, workspace: workspace.id)
        // Before the first check the run's own record is enough.
        guard case .problem(let recorded) = fixture.model.notice(for: stop) else {
            Issue.record("No problem before the first check")
            return
        }
        #expect(recorded.repairID == "sign-in:gcloud auth login")
        let problem = try await signedOut(workspace, in: fixture)
        #expect(fixture.model.notice(for: stop) == .problem(problem))

        var repaired = stop
        repaired.isRepaired = true
        fixture.mac.signIn(to: "gcloud")
        fixture.waitOutTheCache()
        await fixture.check(workspace)
        #expect(fixture.model.notice(for: repaired) == .works(name: "Google Cloud"))
    }

    @Test("An old stop that recorded nothing takes the one problem of its workspace, and never guesses between two")
    func oldStop() async throws {
        let fixture = try Fixture()
        let workspace = fixture.workspace()
        let old = CapabilityStop(
            reason: .resourcesMissing, runID: UUID(), date: fixture.clock.now, workspaceID: workspace.id)
        #expect(fixture.model.notice(for: old) == .checking(name: nil))
        await fixture.check(workspace)
        #expect(fixture.model.notice(for: old) == .canTryAgain)

        fixture.waitOutTheCache()
        let problem = try await signedOut(workspace, in: fixture)
        #expect(fixture.model.notice(for: old) == .problem(problem))

        ExampleTracker.turnOn(fixture.connection(), in: workspace)
        fixture.keys.set(.missing, forKey: "TRACKER_TOKEN")
        await fixture.check(workspace)
        #expect(fixture.model.problems(in: workspace).count == 2)
        #expect(fixture.model.notice(for: old) == .unclear)
    }

    @Test("A key that was refused before ASTRA started is asked about again, and not believed")
    func oldRefusal() async throws {
        let fixture = try Fixture()
        let workspace = fixture.workspace(googleCloud: false)
        let connection = fixture.connection()
        ExampleTracker.turnOn(connection, in: workspace)
        let stop = CapabilityStopFixture.key(
            of: connection.id, at: fixture.clock.now.addingTimeInterval(-3_600), workspace: workspace.id)
        fixture.stops.onNewStops([stop])
        await fixture.check(workspace)
        #expect(fixture.model.problems(in: workspace).isEmpty)

        fixture.service = .noAnswer
        await fixture.model.opened(stop, modelContext: fixture.context)
        #expect(fixture.model.problems(in: workspace).isEmpty)
        fixture.service = .keyRefused
        await fixture.model.opened(stop, modelContext: fixture.context)
        #expect(fixture.model.problem(forConnection: connection.id)?.need == .key)
        #expect(fixture.serviceCalls == 2)
    }

    /// A workspace on screen, whose key refused a run a moment ago.
    private func refusedRun(
        in fixture: Fixture, hasSlot: Bool = true
    ) async throws -> (workspace: Workspace, connection: Connector, stop: CapabilityStop) {
        let workspace = fixture.workspace(googleCloud: false)
        let connection = fixture.connection(hasSlot: hasSlot)
        ExampleTracker.turnOn(connection, in: workspace)
        fixture.model.appeared(workspace)
        await fixture.model.waitForCheck(of: workspace.id)
        #expect(fixture.model.problems(in: workspace).isEmpty)

        fixture.clock.advance(by: 1)
        let stop = CapabilityStopFixture.key(
            of: connection.id, slot: connection.credentialNamespaceID, at: fixture.clock.now, workspace: workspace.id)
        fixture.stops.onNewStops([stop])
        #expect(await fixture.eventually { fixture.model.problem(forConnection: connection.id)?.need == .key })
        await fixture.model.waitForCheck(of: workspace.id)
        fixture.clock.advance(by: 1)
        return (workspace, connection, stop)
    }

    @Test("A key that a run was refused with is a problem until another key is saved, whatever else is edited")
    func newRefusal() async throws {
        let fixture = try Fixture()
        let (workspace, connection, stop) = try await refusedRun(in: fixture)
        connection.name = "Example support"
        connection.baseURL = "https://support.example.org"
        connection.updatedAt = fixture.clock.now
        await fixture.check(workspace)
        #expect(fixture.model.problem(forConnection: connection.id)?.need == .key)

        fixture.replaceKey(of: connection)
        await fixture.check(workspace)
        #expect(fixture.model.problems(in: workspace).isEmpty)

        // Another run began before, with the old key, and ends only now.
        fixture.clock.advance(by: 1)
        fixture.stops.onNewStops([CapabilityStopFixture.key(
            of: connection.id, slot: stop.items.first?.keySlot, at: fixture.clock.now, workspace: workspace.id)])
        await fixture.check(workspace)
        #expect(fixture.model.problems(in: workspace).isEmpty)
        #expect(fixture.serviceCalls == 0)
    }

    @Test("After a restart an edited connection with the refused key is not said to work")
    func renamedAndRestarted() async throws {
        let fixture = try Fixture()
        let workspace = fixture.workspace(googleCloud: false)
        let connection = fixture.connection()
        ExampleTracker.turnOn(connection, in: workspace)
        await fixture.check(workspace)
        let problem = CapabilityProblem.ofConnection(
            connection.id, name: connection.name, need: .key, keys: [], package: ExampleTracker.package)
        let task = try await fixture.stoppedTask(by: problem, in: workspace, secondsAgo: 3_600)
        connection.name = "Example support"
        connection.updatedAt = fixture.clock.now
        await fixture.check(workspace)
        let stop = try #require(fixture.stops[task])
        #expect(!stop.isRepaired)
        #expect(!stop.hasNewKey)
        #expect(stop.stateText == "Needs a key")

        fixture.service = .keyRefused
        await fixture.model.opened(stop, modelContext: fixture.context)
        #expect(fixture.serviceCalls == 1)
        #expect(fixture.model.problem(forConnection: connection.id)?.need == .key)
        #expect(fixture.stops[task]?.isRepaired == false)

        // Another key was saved somewhere else: it can be tried.
        fixture.clock.advance(by: 1)
        fixture.replaceKey(of: connection)
        await fixture.check(workspace)
        #expect(fixture.stops[task]?.hasNewKey == true)
        #expect(fixture.model.notice(for: try #require(fixture.stops[task])) == .canTryAgain)
    }

    @Test("A connection from before keys had a place: the first one is not taken for a new key, and the service is asked once")
    func firstSlot() async throws {
        let fixture = try Fixture()
        fixture.service = .noAnswer
        let (workspace, connection, _) = try await refusedRun(in: fixture, hasSlot: false)
        #expect(fixture.serviceCalls == 0)

        // What a new address does to it. The key is the same one.
        connection.baseURL = "https://support.example.org"
        fixture.replaceKey(of: connection)
        for _ in 0..<2 { await fixture.check(workspace) }
        #expect(await fixture.eventually { fixture.serviceCalls == 1 })
        await fixture.check(workspace)
        #expect(fixture.serviceCalls == 1)
        #expect(fixture.model.problem(forConnection: connection.id)?.need == .key)

        fixture.model.connectionChecked(connection.id, needsKey: false)
        await fixture.check(workspace)
        #expect(fixture.model.problems(in: workspace).isEmpty)
    }
}

/// Stops as the reader gives them.
enum CapabilityStopFixture {
    static func signIn(at date: Date, workspace: UUID?, runID: UUID = UUID()) -> CapabilityStop {
        var stop = CapabilityStop(reason: .sessionExpired, runID: runID, date: date, workspaceID: workspace)
        stop.repair = CLISessionExpiryClassifier.googleCloud.repair
        return stop
    }

    static func key(
        of connection: UUID, slot: UUID? = nil, at date: Date, workspace: UUID?, runID: UUID = UUID()
    ) -> CapabilityStop {
        CapabilityStop(
            reason: .connectionCheckFailed, runID: runID, date: date, workspaceID: workspace,
            items: [.init(
                packageID: ExampleTracker.id, packageName: "Example tracker", need: .key,
                repairID: CapabilityProblem.keyRepairID(of: connection), connectionID: connection,
                connectionName: "Example tickets", keySlot: slot)])
    }
}
