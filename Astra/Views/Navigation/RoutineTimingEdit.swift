import Foundation

/// A change of the times on the page of a routine.
///
/// Each step is saved at once, but a single run takes two: the day, and then
/// the time. A step whose time has passed would turn the routine off, so it
/// waits on the page until there is a time to come.
struct RoutineTimingEdit: Equatable {
    /// What the fields show in place of the saved times.
    private(set) var waiting: RoutineTiming?

    /// Gives back what has to be saved now.
    mutating func take(
        _ timing: RoutineTiming, saved: RoutineTiming, now: Date, calendar: Calendar = .current
    ) -> RoutineTiming? {
        waiting = nil
        // Also a time that has passed, when the routine already ran then.
        guard timing != saved else { return nil }
        guard !timing.hasPassed(now: now, calendar: calendar) else {
            waiting = timing
            return nil
        }
        return timing
    }
}
