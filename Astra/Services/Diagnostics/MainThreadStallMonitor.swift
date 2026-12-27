import Foundation
import Darwin
import ASTRACore

/// Reports when the main thread stops servicing its run loop.
///
/// **Why the existing telemetry cannot see this.** Every `PerformanceTelemetry`
/// call site measures a scope it eventually leaves. A SwiftUI AttributeGraph
/// live-lock never leaves one: the main thread enters `NSHostingView.layout()`
/// → `GraphHost.flushTransactions()` and stays there. Nothing logs, because
/// nothing finishes. In the 2026-09-02 production logs that produced minutes
/// classified as *idle at 0.5% busy* while the process burned 99% of a core —
/// the quietest the log ever gets is when the app is most wedged, which is
/// exactly backwards.
///
/// So the heartbeat is written by a run-loop observer on the main thread, and
/// the *check* runs on a background queue that the stall cannot reach. A main
/// thread that never returns to its run loop stops stamping, and the watchdog
/// notices on its own schedule.
///
/// **What it records, and why that field.** `rss_mb` and `footprint_mb` are
/// sampled at every report because they are what separates ASTRA's two freeze
/// signatures without a debugger attached: the AttributeGraph live-lock grows
/// roughly 0.7 GB/min in autoreleased temporaries that the parked run loop
/// never drains, while a main-actor compute loop (a path filter over a huge
/// task folder, say) sits flat. Working that out from the outside costs a
/// `sample` and a `vmmap` against a process the user usually just wants to
/// kill; recording two integers makes the next report answer it by itself.
///
/// **Where it stalled, not just that it did.** The two memory numbers separate
/// the freeze signatures but name no code, so every stall so far has cost a
/// `sample` against a stripped binary and a symbolication pass, usually after
/// the process is gone. The report now also carries `phase` — the innermost
/// instrumented scope the main thread published on its way in, see
/// `MainThreadPhase` — and `run_loop_activity`, the loop stage it last reached.
/// Neither is a backtrace; together they turn "the main thread wedged" into a
/// starting point a log search can act on.
///
/// **Whose stall it was.** Everything above describes ASTRA. A main thread that
/// is paged back in, or starved of a core by a build on the same machine,
/// stalls in exactly the same way and names no code of ours. The report also
/// carries `SystemPressureSnapshot` — load, memory pressure, swap, this
/// process's page-ins, the main thread's priority — so that case can be read
/// off the line.
///
/// **The stack, for the stalls no phase names.** `phase` can only name code
/// somebody marked. Over eight days of production logs 1,834 of 1,884 reports
/// carried `phase=none`, so 198 minutes of frozen window pointed at nothing.
/// Each report is now followed by a `main_thread_stall_stack` line holding the
/// main thread's call stack as `image+offset`; see `MainThreadStackSampler`.
///
/// The monitor is diagnostic only. It never kills or unwinds anything — a
/// watchdog that acts on its own reading is a second failure mode. Reading the
/// stack pauses the main thread for the length of a frame-pointer walk, which
/// it only does once that thread has already been stalled for seconds.
final class MainThreadStallMonitor: @unchecked Sendable {
    /// Long enough that a slow-but-finishing operation — a big fetch, a
    /// synchronous export — does not report, short enough to catch a stall
    /// while the user still associates it with what they just did. Beachballing
    /// starts somewhere around 2 s; this sits above the noisy end of that.
    static let defaultStallThreshold: TimeInterval = 3.0

    /// The watchdog wakes on this cadence. Fine enough to time a stall to
    /// within a poll, coarse enough that an idle app is not being woken to no
    /// purpose.
    static let defaultPollInterval: TimeInterval = 1.0

    /// Re-reports an ongoing stall on a widening schedule. A live-lock lasts
    /// hours — the 2026-08-18 instance ran 2h56m — and one line at the start
    /// tells you nothing about whether it ever ended or how the footprint
    /// moved. Doubling keeps a long wedge to a couple of dozen lines while
    /// still sampling memory often enough to show a growth rate.
    static let escalationFactor: Double = 2.0

    static let shared = MainThreadStallMonitor()

    private let lock = NSLock()
    private let stallThreshold: TimeInterval
    private let pollInterval: TimeInterval
    private let queue = DispatchQueue(label: "com.astra.main-thread-stall-monitor", qos: .utility)

    private var observer: CFRunLoopObserver?
    private var timer: DispatchSourceTimer?
    /// Mach absolute time of the last run-loop activity on the main thread.
    private var lastHeartbeat: UInt64 = DispatchTime.now().uptimeNanoseconds
    /// Whether the last activity seen was `.beforeWaiting` — the run loop
    /// parking itself because it has nothing to do. An app sitting idle in the
    /// background stops stamping for exactly as long as nobody touches it,
    /// which looks identical to a wedge if you only read the timestamp. It is
    /// the opposite: the main thread reached the one point in the loop it can
    /// only reach by being free.
    private var isWaiting = false
    /// The last run-loop activity the main thread reached before it stopped
    /// stamping. Already observed for `isWaiting`; recording which phase it was
    /// costs nothing and narrows the search independently of the app-level
    /// marker — a wedge in `afterWaiting` is a source callback, one in
    /// `beforeTimers` is a timer handler, and one in `beforeWaiting` means the
    /// loop was on its way to park when something stopped it.
    private var lastActivity: CFRunLoopActivity = []
    /// Set while a stall is being reported, so recovery can log the total.
    private var stallStartedAt: UInt64?
    private var nextReportThreshold: TimeInterval = 0
    private var reportCount = 0

    /// Stalls seen since launch. Nothing in the app reads it; it exists so a
    /// test can tell "detected and reported" from "never fired".
    private(set) var reportedStallCountForTesting = 0

    /// The stacks the most recent reports carried, oldest first, for the same
    /// reason. Read under the lock: the watchdog appends from its own queue
    /// while a test reads from the main thread. A stack arrives a moment after
    /// the count above moves, because the stall is counted before it is
    /// sampled, so a test waits for this rather than inferring it from that.
    var reportedStacksForTesting: [[UInt]] {
        lock.lock()
        defer { lock.unlock() }
        return reportedStacks
    }
    private var reportedStacks: [[UInt]] = []
    private static let retainedStackCount = 8

    init(
        stallThreshold: TimeInterval = MainThreadStallMonitor.defaultStallThreshold,
        pollInterval: TimeInterval = MainThreadStallMonitor.defaultPollInterval
    ) {
        self.stallThreshold = stallThreshold
        self.pollInterval = pollInterval
    }

    /// Installs the heartbeat and starts the watchdog. Call once, from the main
    /// thread, after AppKit has a run loop to observe.
    @MainActor
    func start() {
        lock.lock()
        guard observer == nil, timer == nil else {
            lock.unlock()
            return
        }
        lock.unlock()
        MainThreadStackSampler.install()

        // Every activity, not just `.beforeWaiting`: the point is to know the
        // run loop is still turning at all, and a stall inside a source-0
        // callback never reaches the waiting phase.
        let activities = CFRunLoopActivity.allActivities.rawValue
        let runLoopObserver = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault,
            activities,
            true,
            0
        ) { [weak self] _, activity in
            self?.beat(activity: activity)
        }
        if let runLoopObserver {
            CFRunLoopAddObserver(CFRunLoopGetMain(), runLoopObserver, .commonModes)
        }

        let watchdog = DispatchSource.makeTimerSource(queue: queue)
        watchdog.schedule(deadline: .now() + pollInterval, repeating: pollInterval, leeway: .milliseconds(100))
        watchdog.setEventHandler { [weak self] in
            self?.check()
        }

        lock.lock()
        observer = runLoopObserver
        timer = watchdog
        lastHeartbeat = DispatchTime.now().uptimeNanoseconds
        lock.unlock()
        watchdog.resume()
    }

    func stop() {
        lock.lock()
        let runLoopObserver = observer
        let watchdog = timer
        observer = nil
        timer = nil
        lock.unlock()

        watchdog?.cancel()
        if let runLoopObserver {
            CFRunLoopRemoveObserver(CFRunLoopGetMain(), runLoopObserver, .commonModes)
        }
    }

    /// Seconds from `start` to `end`, saturating at zero.
    ///
    /// Both callers below read the clock and compare it against a timestamp the
    /// other thread owns. Wrapping subtraction turns any moment where those
    /// arrive out of order into `UInt64.max` nanoseconds, and the monitor's
    /// first production launch duly reported a main thread stalled for
    /// 18446744073.7 s. A stall that resolved itself is zero seconds long.
    /// Not `private`: the wraparound it prevents is invisible in any assertion
    /// about the monitor's behaviour, so a test calls this directly.
    static func seconds(from start: UInt64, to end: UInt64) -> Double {
        guard end > start else { return 0 }
        return Double(end - start) / 1_000_000_000
    }

    private func beat(activity: CFRunLoopActivity) {
        lock.lock()
        // Read under the lock: the watchdog is comparing against `lastHeartbeat`
        // and must never see a stamp from before a value it already read.
        let now = DispatchTime.now().uptimeNanoseconds
        let stalledSince = stallStartedAt
        lastHeartbeat = now
        isWaiting = activity == .beforeWaiting
        lastActivity = activity
        stallStartedAt = nil
        nextReportThreshold = 0
        let count = reportCount
        reportCount = 0
        lock.unlock()

        guard let stalledSince, count > 0 else { return }
        // No phase on the recovery line. It is emitted from the main thread
        // *after* the run loop turned again, by which point the scope that
        // wedged has returned and unwound — the marker would name whatever is
        // open now, which reads like a culprit and is not one.
        report(
            event: "main_thread_stall_recovered",
            seconds: Self.seconds(from: stalledSince, to: now),
            level: .warning,
            activity: activity,
            phase: nil,
            // `beat` just stamped this, so it is by definition current: the
            // recovery line carries no phase to validate anyway.
            heartbeatAtDetection: now,
            // No stack either, for the same reason as the phase: this runs on
            // the main thread, after whatever wedged it has returned.
            stack: []
        )
    }

    private func check() {
        lock.lock()
        // Taken inside the lock for the same reason as in `beat`: sampling it
        // outside let the main thread stamp a *newer* heartbeat while this
        // thread was still waiting to acquire, which read as a stall of
        // 584 years rather than of nothing at all.
        let now = DispatchTime.now().uptimeNanoseconds
        // Parked, not wedged. `beat` already cleared any stall in progress and
        // logged its recovery on the way in here.
        guard !isWaiting else {
            lock.unlock()
            return
        }
        let elapsed = Self.seconds(from: lastHeartbeat, to: now)
        guard elapsed >= stallThreshold else {
            lock.unlock()
            return
        }
        if stallStartedAt == nil {
            stallStartedAt = lastHeartbeat
            nextReportThreshold = stallThreshold
        }
        guard elapsed >= nextReportThreshold else {
            lock.unlock()
            return
        }
        nextReportThreshold = elapsed * Self.escalationFactor
        reportCount += 1
        reportedStallCountForTesting += 1
        let isFirst = reportCount == 1
        // Both captured here, at detection, rather than inside `report`.
        // Everything after this unlock races the main thread waking up: the
        // scope that wedged unwinds through its own `defer`, and `beat` stamps
        // a fresh activity. Reading either afterwards would attach `phase=none`
        // — or worse, an unrelated scope entered during the recovery — to a
        // stall whose duration describes the wedge that just ended.
        //
        // Capturing early narrows that window but cannot close it: `pop()`
        // takes only the phase lock and never waits on this one, so the main
        // thread can still unwind while the report is being built. The
        // generation carried alongside is what closes it — `report` re-checks
        // it and downgrades the label rather than asserting a scope that has
        // already returned. Reading the phase here is a `trylock`, so taking it
        // under this lock cannot deadlock against the main thread.
        let activity = lastActivity
        let phase = MainThreadPhase.reading()
        let heartbeatAtDetection = lastHeartbeat
        lock.unlock()

        // Outside the lock: `beat` takes it, and a main thread stopped while
        // holding it would leave this thread waiting on a thread it stopped.
        let stack = MainThreadStackSampler.captureMainThread()

        report(
            event: "main_thread_stall",
            seconds: elapsed,
            // The first line of a stall is the one a log search has to find.
            // Continuations of the same stall stay at warning so a two-hour
            // wedge does not fill the error channel with one event.
            level: isFirst ? .error : .warning,
            activity: activity,
            phase: phase,
            heartbeatAtDetection: heartbeatAtDetection,
            stack: stack
        )
    }

    /// Emits one line from values its caller captured.
    ///
    /// Takes `activity` and `phase` rather than reading them because both
    /// describe a moment that has already passed by the time this runs: the
    /// memory sample below is a `task_info` syscall, and a short stall can end
    /// inside it.
    private func report(
        event: String,
        seconds: Double,
        level: LogLevel,
        activity: CFRunLoopActivity,
        phase: MainThreadPhase.Reading?,
        heartbeatAtDetection: UInt64,
        stack: [UInt]
    ) {
        let memory = Self.memoryFootprint()
        let pressure = SystemPressureSnapshot.current()
        // Two independent signs that the label stopped being about this stall,
        // checked after the memory syscall because that is the longest thing
        // between detection and this line.
        //
        // The phase stack moving means the main thread is unwinding scopes. The
        // heartbeat advancing means it reached its run loop again — and that
        // one also covers the gap *before* the phase was read, which the
        // generation alone cannot: a pop takes only the phase lock, so a thread
        // that woke between the elapsed check and the read would have been
        // sampled already-idle, with a generation that then never changes.
        // `beat` has to take this lock to stamp, so its progress is visible
        // here even when the pop was not.
        //
        // Closing that first gap outright would mean `pop()` taking the monitor
        // lock, putting a lock shared with a background watchdog on a path that
        // runs several times per keystroke — trading main-thread latency for a
        // diagnostic. Detecting it and saying so is the better side of that.
        lock.lock()
        let heartbeatMoved = lastHeartbeat != heartbeatAtDetection
        lock.unlock()

        let validated = phase.map { reading -> MainThreadPhase.Snapshot in
            // An unreadable stack is already the weakest claim there is;
            // validating it would relabel every contention as `stale`, because
            // its sentinel generation never matches a live one.
            guard reading.snapshot != .unavailable else { return .unavailable }
            let moved = heartbeatMoved || MainThreadPhase.hasMutated(since: reading.generation)
            return moved ? .stale : reading.snapshot
        }

        PerformanceTelemetry.log(
            event,
            durationMilliseconds: seconds * 1000,
            level: level,
            fields: Self.reportFields(
                seconds: seconds,
                memory: memory,
                activity: activity,
                phase: validated,
                pressure: pressure
            )
        )

        guard !stack.isEmpty else { return }
        lock.lock()
        reportedStacks.append(stack)
        if reportedStacks.count > Self.retainedStackCount { reportedStacks.removeFirst() }
        lock.unlock()
        // Its own line: a stall line is already near the logger's length
        // limit. `current` carries the same doubt the phase does — a main
        // thread that reached its run loop again before it was stopped was
        // sampled doing something else.
        PerformanceTelemetry.log(
            "main_thread_stall_stack",
            level: .warning,
            fields: MainThreadStackSampler.telemetryFields(
                for: MainThreadStackSampler.frames(for: stack),
                isCurrent: !heartbeatMoved
            )
        )
    }

    /// The fields of one stall line.
    ///
    /// Split out from `report` so the contract a log search depends on can be
    /// asserted directly: the reporting path itself only runs while the main
    /// thread is wedged, which is not a state a test can hold open while it
    /// reads back what was emitted.
    static func reportFields(
        seconds: Double,
        memory: (residentMegabytes: Int, footprintMegabytes: Int),
        activity: CFRunLoopActivity,
        phase: MainThreadPhase.Snapshot?,
        pressure: SystemPressureSnapshot? = nil
    ) -> [String: String] {
        var fields = [
            "stalled_s": String(format: "%.1f", seconds),
            "rss_mb": String(memory.residentMegabytes),
            "footprint_mb": String(memory.footprintMegabytes),
            "run_loop_activity": activityName(activity)
        ]
        if let phase {
            fields.merge(phase.telemetryFields) { _, new in new }
        }
        // Whether the machine, not just this process, was struggling. The
        // two are separable only when both are on the same line.
        if let pressure {
            fields.merge(pressure.telemetryFields) { _, new in new }
        }
        return fields
    }

    /// The run-loop stage the main thread last reached, as a log token.
    ///
    /// `CFRunLoopActivity` is an option set, and the observer is registered for
    /// every activity, so each callback carries exactly one bit — but it is
    /// matched rather than switched because an empty value is reachable: the
    /// monitor can report before the run loop has stamped anything at all.
    static func activityName(_ activity: CFRunLoopActivity) -> String {
        switch activity {
        case .entry: return "entry"
        case .beforeTimers: return "before_timers"
        case .beforeSources: return "before_sources"
        case .beforeWaiting: return "before_waiting"
        case .afterWaiting: return "after_waiting"
        case .exit: return "exit"
        default: return "unknown"
        }
    }

    /// Resident size and phys-footprint in MB, read out of the kernel's task
    /// info. `phys_footprint` is the number Activity Monitor shows as "Memory"
    /// and the one that keeps climbing during the live-lock; RSS alone has
    /// under-reported it before, with tens of gigabytes sitting in swap.
    static func memoryFootprint() -> (residentMegabytes: Int, footprintMegabytes: Int) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return (0, 0) }
        let megabyte = 1024.0 * 1024.0
        return (
            residentMegabytes: Int(Double(info.resident_size) / megabyte),
            footprintMegabytes: Int(Double(info.phys_footprint) / megabyte)
        )
    }
}
