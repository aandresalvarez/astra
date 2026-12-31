import SwiftUI

/// The state of a run in the icons, colors and words of the task that has it.
struct RoutineRunLook: Equatable {
    let title: String
    let symbolName: String
    let color: Color

    init(_ state: RoutineRun.State) {
        (title, symbolName, color) = switch state {
        case .waiting: ("Waiting", "clock", Stanford.textSecondary)
        case .running: ("Running", "circle.dotted", Stanford.running)
        case .finished: ("Run finished", "checkmark.circle", Stanford.completed)
        case .needsPerson: ("Needs you", "person.crop.circle", Stanford.pendingUser)
        case .failed: ("Run failed", "exclamationmark.triangle", Stanford.failed)
        case .cancelled: ("Cancelled", "minus.circle", Stanford.textSecondary)
        }
    }

    /// What the line of a run says: its answer, or why there is none.
    static func sentence(of run: RoutineRun, stop: RoutineStop? = nil) -> String {
        switch run.state {
        case .waiting: "It waits for its turn."
        case .running: "Working on it."
        case .needsPerson: "It needs you."
        case .finished: run.answer.isEmpty ? "It finished without an answer." : run.answer
        case .failed: stop?.reason ?? (run.answer.isEmpty ? "It did not finish." : run.answer)
        case .cancelled: run.answer.isEmpty ? "It was stopped." : run.answer
        }
    }
}

/// The right side of a routine in the list: how its last run ended.
struct RoutineRowStatus: Equatable {
    let text: String
    var symbolName: String?
    var color = Stanford.textSecondary
    var help = ""
    /// These words are for the person, and not only a record.
    var needsPerson = false

    /// - Parameters:
    ///   - ranBefore: when it ran, for a routine whose runs are gone.
    ///   - past: "Today at 8:00", for a date.
    init(
        isOn: Bool, stop: RoutineStop?, last: RoutineRun?, ranBefore: Date?, past: (Date) -> String
    ) {
        if isOn, let stop {
            text = stop.rowText
            symbolName = "exclamationmark.triangle"
            color = Stanford.statusWarn
            help = stop.lastRun
            needsPerson = true
        } else if let last {
            let look = RoutineRunLook(last.state)
            needsPerson = last.state == .needsPerson
            text = last.isActive || needsPerson ? look.title : past(last.date)
            symbolName = look.symbolName
            color = look.color
            help = RoutineRunLook.sentence(of: last, stop: stop)
        } else {
            text = ranBefore.map(past) ?? RoutinePageText.hasNotRun
        }
    }
}
