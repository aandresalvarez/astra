import Foundation
import Testing
@testable import ASTRA

/// Counts the two system calls an `AppNapHold` makes.
final class AppNapHoldRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var begun: [(options: ProcessInfo.ActivityOptions, reason: String, token: NSObject)] = []
    private var ended: [ObjectIdentifier] = []
    private var waits: [Duration] = []
    private var settled = false

    var system: AppNapHold.System {
        AppNapHold.System(
            begin: { [self] options, reason in
                let token = NSObject()
                lock.withLock { begun.append((options, reason, token)) }
                return token
            },
            end: { [self] token in lock.withLock { ended.append(ObjectIdentifier(token)) } },
            sleep: { [self] duration in
                lock.withLock { waits.append(duration) }
                while !lock.withLock({ settled }) { try? await Task.sleep(for: .milliseconds(1)) }
            }
        )
    }

    /// Lets every wait asked for so far, and later ones, come to its end.
    func settle() { lock.withLock { settled = true } }
    var requestedWaits: [Duration] { lock.withLock { waits } }

    var options: [ProcessInfo.ActivityOptions] { lock.withLock { begun.map(\.options) } }
    var beginCount: Int { lock.withLock { begun.count } }
    var endCount: Int { lock.withLock { ended.count } }
    /// Each activity ended once, and none that was never begun.
    var isBalanced: Bool {
        lock.withLock { ended.count == begun.count && Set(ended) == Set(begun.map { ObjectIdentifier($0.token) }) }
    }
}

@Suite("App Nap hold")
struct AppNapHoldTests {
    @Test("One hold covers any number of repeated requests, and ends once")
    func repeatedAnswersDoNothing() {
        let recorder = AppNapHoldRecorder()
        let hold = AppNapHold(reason: "Test", system: recorder.system)

        hold.update(isNeeded: false)
        #expect(recorder.beginCount == 0 && recorder.endCount == 0)

        hold.update(isNeeded: true)
        hold.update(isNeeded: true)
        #expect(recorder.beginCount == 1 && recorder.endCount == 0)

        hold.update(isNeeded: false)
        hold.update(isNeeded: false)
        #expect(recorder.beginCount == 1 && recorder.isBalanced)

        // It can be taken again: the queue holds it once per busy period.
        hold.update(isNeeded: true)
        #expect(recorder.beginCount == 2 && recorder.endCount == 1)
        hold.update(isNeeded: false)
        #expect(recorder.isBalanced)
    }

    @Test("The request keeps the main thread at full priority and lets the Mac sleep")
    func optionsKeepPriorityWithoutBlockingSleep() {
        let recorder = AppNapHoldRecorder()
        let hold = AppNapHold(reason: "Test", system: recorder.system)
        hold.update(isNeeded: true)

        #expect(recorder.options.count == 1)
        for options in recorder.options {
            // Without this one the main thread stays at priority 20.
            #expect(options.contains(.latencyCritical))
            #expect(options.contains(.userInitiatedAllowingIdleSystemSleep))
            #expect(!options.contains(.idleSystemSleepDisabled))
            #expect(!options.contains(.idleDisplaySleepDisabled))
        }
    }

    @Test("A hold dropped by its owner ends")
    func releasedHoldEnds() {
        let recorder = AppNapHoldRecorder()
        do {
            let hold = AppNapHold(reason: "Test", system: recorder.system)
            hold.update(isNeeded: true)
            #expect(recorder.endCount == 0)
        }
        #expect(recorder.beginCount == 1 && recorder.isBalanced)
    }

    /// Bounded by a count of polls, not by time.
    private func eventually(_ predicate: () -> Bool) async -> Bool {
        for _ in 0..<10_000 where !predicate() { try? await Task.sleep(for: .milliseconds(1)) }
        return predicate()
    }

    @Test("Work is held until the screen has settled, and its caller does not wait for that")
    @MainActor
    func workIsHeldUntilSettled() async {
        let recorder = AppNapHoldRecorder()
        await AppNapHold.during("Test", system: recorder.system) {
            #expect(recorder.beginCount == 1 && recorder.endCount == 0)
            await Task.yield()
            #expect(recorder.requestedWaits.isEmpty)
        }
        // Back here while the hold is still on.
        #expect(await eventually { recorder.requestedWaits == [AppNapHold.settlingTime] })
        #expect(recorder.endCount == 0)
        recorder.settle()
        #expect(await eventually { recorder.isBalanced })
        #expect(recorder.beginCount == 1)
    }

    @Test("Cancelled work ends its hold too")
    @MainActor
    func cancelledWorkEndsItsHold() async {
        let recorder = AppNapHoldRecorder()
        recorder.settle()
        let work = Task { @MainActor in
            await AppNapHold.during("Test", system: recorder.system) {
                while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) }
            }
        }
        #expect(await eventually { recorder.beginCount == 1 })
        #expect(recorder.endCount == 0)
        work.cancel()
        await work.value
        #expect(await eventually { recorder.isBalanced })
    }

    @Test("Opening a task holds for the whole context refresh")
    func taskOpenRefreshIsHeld() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Astra/Views/TaskMainView.swift"), encoding: .utf8)
        // The one place the refresh is started, for a task open and for a run
        // that generated files. A second, unheld start would show up here.
        #expect(source.contains("AppNapHold.during(\"Opening a task\") { await refreshTaskContextState(phase: phase) }"))
        #expect(source.components(separatedBy: "await refreshTaskContextState(").count == 2)
    }
}
