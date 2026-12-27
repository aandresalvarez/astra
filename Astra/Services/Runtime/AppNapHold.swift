import Foundation

/// Asks macOS to keep ASTRA at full speed while it works for the user.
///
/// About 30 s after the last window is hidden or fully covered, macOS puts an
/// app in App Nap: the main thread drops from priority 47 to 4 and runs on the
/// slow cores. Measured on a copy of a large library with every window hidden,
/// opening the largest task again stalled the main thread for 13 to 19 s in App
/// Nap and not at all with App Nap off. Provider processes are not slowed, only
/// the app that reads their output.
///
/// A hold is for work with an end: a run in progress, a task being opened. An
/// idle ASTRA, or one whose task waits for a folder another task holds, should
/// nap, so nothing holds this for them.
///
/// Holds are independent. macOS keeps the app awake until the last one ends.
final class AppNapHold: @unchecked Sendable {
    /// `.latencyCritical` is what keeps the main thread at its normal priority.
    /// Without it the app leaves App Nap but the thread stays at 20, and the
    /// same task open still stalled for 7.9 s. The Mac may still go to sleep.
    static let options: ProcessInfo.ActivityOptions = [.userInitiatedAllowingIdleSystemSleep, .latencyCritical]

    /// How long an open stays held after its refresh. What the refresh changes
    /// is drawn afterwards, by views with no common end to wait for: about a
    /// second of work awake. Released with the refresh, the app napped within
    /// 2 s and that work stalled for 3.9 s.
    static let settlingTime: Duration = .seconds(10)

    /// The system calls, replaceable so a test can count them.
    struct System {
        var begin: (ProcessInfo.ActivityOptions, String) -> NSObjectProtocol = {
            ProcessInfo.processInfo.beginActivity(options: $0, reason: $1)
        }
        var end: (NSObjectProtocol) -> Void = { ProcessInfo.processInfo.endActivity($0) }
        var sleep: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    }

    private let reason: String
    private let system: System
    private let lock = NSLock()
    private var activity: NSObjectProtocol?

    init(reason: String, system: System = System()) {
        self.reason = reason
        self.system = system
    }

    deinit { update(isNeeded: false) }

    /// Starts or ends the hold. Repeating the current answer does nothing, so
    /// an owner can call this on every change of the state it follows.
    func update(isNeeded: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if isNeeded, activity == nil {
            activity = system.begin(Self.options, reason)
        } else if !isNeeded, let held = activity {
            activity = nil
            system.end(held)
        }
    }

    /// Holds from the start of `work` until `settlingTime` after it returns,
    /// however it ends. The caller gets control back when `work` returns.
    @MainActor
    static func during(_ reason: String, system: System = System(), _ work: @MainActor () async -> Void) async {
        let hold = AppNapHold(reason: reason, system: system)
        hold.update(isNeeded: true)
        await work()
        // Unstructured, so cancelling the caller does not cut it short.
        Task {
            await system.sleep(settlingTime)
            hold.update(isNeeded: false)
        }
    }
}
