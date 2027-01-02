import Foundation

/// The line under the name of a routine: when it runs, and whether it does.
struct RoutineStateLine: Equatable {
    var isArchived = false
    var isOn = true
    /// It has one time only.
    var isOnce = false
    var hasRun = false
    var stop: RoutineStop?
    /// "Every day at 8:00".
    var when: String
    /// "tomorrow at 8:00". Nil when there is no time to come. It is also there
    /// for a routine that is off.
    var next: String?

    private var hasPassed: Bool { isOnce && next == nil }

    var text: String {
        if isArchived { return "Stopped, because this workspace is archived." }
        // One that had its only time is off, and the stop is still the news.
        if let stop, isOn || hasPassed {
            let line = "\(when). \(stop.lastRun)"
            return next.map { "\(line) It runs again \($0)." } ?? line
        }
        if hasPassed {
            if hasRun { return "\(when). It ran, and it does not run again." }
            return isOn ? "\(when)." : "\(when). \(RoutinePageText.timeHasPassed)"
        }
        guard isOn else { return "Off. It does not run until you turn it on." }
        guard let next else { return "\(when)." }
        if isOnce { return "\(when). It runs once." }
        return hasRun ? "\(when). It runs again \(next)." : "\(when). \(RoutinePageText.firstRun(next))"
    }
}
