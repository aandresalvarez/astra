import Foundation
import SwiftData
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// Routines of a workspace for the tests of their pages. The store is in
/// memory.
@MainActor
struct RoutinePagesFixture {
    /// Retained for the process: a view with a query that outlives its
    /// container traps in a later suite.
    private static var retained: [ModelContainer] = []

    let container: ModelContainer
    let workspace: Workspace

    var context: ModelContext { container.mainContext }

    init(_ name: String = "Example reports") throws {
        container = try ModelContainer(
            for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        Self.retained.append(container)
        workspace = Workspace(name: name, primaryPath: "")
        container.mainContext.insert(workspace)
    }

    @discardableResult
    func routine(_ name: String, request: String = "List the open requests.") throws -> TaskSchedule {
        let routine = TaskSchedule(name: name, goal: request, workspace: workspace, scheduleType: .daily)
        context.insert(routine)
        try context.save()
        return routine
    }

    /// A routine whose runs take their text from a template.
    func templateRoutine() throws -> TaskSchedule {
        let template = TaskTemplate(name: "Report", mainGoal: "The text of the template", workspace: workspace)
        context.insert(template)
        let routine = try routine("Weekly report", request: "A text that no run uses")
        routine.templateID = template.id
        try context.save()
        return routine
    }

    static func problem(_ name: String = "Jira", need: CapabilityNeed = .key, repairID: String = "key:1") -> CapabilityProblem {
        CapabilityProblem(packageID: "example", capabilityName: name, need: need, repairID: repairID)
    }

    static func run(
        _ state: RoutineRun.State, answer: String = "", date: Date = Date(timeIntervalSince1970: 0)
    ) -> RoutineRun {
        RoutineRun(id: "run", date: date, state: state, answer: answer, ran: nil, opens: nil)
    }
}
