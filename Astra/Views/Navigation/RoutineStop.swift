import Foundation
import SwiftData
import ASTRAModels

/// A routine whose runs fail: the last one ended because of a capability, and
/// nobody has repaired that since. The clock still starts it.
struct RoutineStop: Equatable {
    /// What the page offers above the title.
    enum Notice: Equatable {
        case repair(CapabilityProblem)
        /// More than one capability is broken, and the run did not say which
        /// one stopped it.
        case openCapabilities
        /// The first check of the workspace is not finished.
        case none
    }

    /// The connection or the capability. Nil when nobody knows which.
    let name: String?
    let need: CapabilityNeed?
    let notice: Notice

    /// Beside the routine in the list.
    var rowText: String {
        guard let name else { return "Stopped: a capability needs you" }
        return switch need {
        case .key: "Stopped: \(name) needs a key"
        case .signIn: "Stopped: \(name) needs sign-in"
        case .keyUnreadable: "Stopped: ASTRA cannot read the key for \(name)"
        case .program, .access, .setup, nil: "Stopped: \(name) needs setup"
        }
    }

    /// For the line of the run.
    var reason: String { "It stopped, \(because)" }
    /// For the routine, which goes on.
    var lastRun: String { "The last run stopped, \(because)" }
    private var because: String { "because \(name ?? "a capability") does not work." }

    init(name: String?, need: CapabilityNeed?, notice: Notice) {
        self.name = name
        self.need = need
        self.notice = notice
    }

    /// - Parameters:
    ///   - last: how the newest run ended.
    ///   - notice: what the task page would say about the same stop.
    ///   - broken: what does not work in the workspace now. Nil when the stop is
    ///     one that `CapabilityAttentionModel` follows: it learns of a repair by
    ///     itself. Of another stop only this says whether it still counts.
    @MainActor
    init?(
        last: RoutineRun.State, stop: CapabilityStop, notice: CapabilityAttentionModel.TaskNotice,
        broken: [CapabilityProblem]? = nil
    ) {
        // Nobody sees the repair of the other stops, and the routine would
        // read "Stopped" also after it.
        guard last == .failed, stop.hasNotice, !stop.isRepaired, !stop.hasNewKey else { return nil }
        switch notice {
        case .problem(let problem):
            if let broken, !broken.contains(where: { $0.repairID == problem.repairID }) { return nil }
            self.init(name: problem.name, need: problem.need, notice: .repair(problem))
        case .unclear:
            self.init(name: nil, need: nil, notice: .openCapabilities)
        case .checking(let name):
            self.init(name: name, need: stop.need, notice: .none)
        case .works, .canTryAgain:
            return nil
        }
    }

    /// The task that ran and the one that has the answer can be two, and either
    /// can have the stop.
    @MainActor
    static func current(
        of routine: TaskSchedule, in workspace: Workspace, state: RoutinePagesState, attention: CapabilityAttentionModel?
    ) -> RoutineStop? {
        guard let attention, workspace.isInUse, let last = state.runs.runs(of: routine).first,
              last.state == .failed else { return nil }
        let tasks = [last.ran, last.opens].compactMap { $0 }
        if let stop = tasks.lazy.compactMap({ attention.stops.byTask[$0] }).first {
            return RoutineStop(last: last.state, stop: stop, notice: attention.notice(for: stop))
        }
        guard let stop = last.ran.flatMap({ state.stops.byTask[$0] }) else { return nil }
        return RoutineStop(
            last: last.state, stop: stop, notice: attention.notice(for: stop), broken: attention.problems(in: workspace)
        )
    }
}
