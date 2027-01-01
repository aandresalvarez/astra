import ASTRAModels
import Foundation

/// The open page of a routine, as far as the header is concerned.
struct WorkspaceHeaderRoutine: Equatable {
    enum RunNow: Equatable {
        case ready
        /// One of its runs waits or goes on.
        case running
        /// A capability stopped it, and it would only stop there again.
        case stopped
    }

    /// Nil for a new routine.
    let id: UUID?
    let title: String
    /// Nil where there is nothing to run: a new routine, or an archived
    /// workspace.
    let runNow: RunNow?

    init(id: UUID?, title: String, runNow: RunNow? = nil) {
        self.id = id
        self.title = title
        self.runNow = runNow
    }

    /// Nil for the list, which has the row with the sections.
    @MainActor
    init?(
        _ page: RoutineOpenPage, isArchived: Bool, isRunning: (TaskSchedule) -> Bool, isStopped: (TaskSchedule) -> Bool
    ) {
        switch page {
        case .list:
            return nil
        case .new(let taskID):
            self.init(id: nil, title: RoutinePageText.title(repeats: taskID != nil))
        case .routine(let routine):
            let runNow: RunNow? = isArchived ? nil
                : isRunning(routine) ? .running : isStopped(routine) ? .stopped : .ready
            self.init(id: routine.id, title: routine.name, runNow: runNow)
        }
    }
}

extension WorkspaceHeaderRoutine.RunNow {
    var title: String { self == .running ? "Running" : "Run now" }
    var symbolName: String { self == .running ? "circle.dotted" : "play" }

    var help: String {
        switch self {
        case .ready: "Run this routine once, now"
        case .running: "This routine is running"
        case .stopped: "A capability of this routine needs you first"
        }
    }
}
