import SwiftData
import SwiftUI
import ASTRACore
import ASTRAModels

/// "It can use" for a routine that names its skills. Its runs get these, and
/// not the ones that its text asks for.
struct RoutineChosenSkillsRow: View {
    let routine: TaskSchedule
    let workspace: Workspace
    let openCapabilities: () -> Void
    let useSkillsOfWorkspace: () -> Void

    @Environment(\.modelContext) private var modelContext
    @Environment(\.isWorkspaceArchived) private var isArchived
    /// The names of what a routine here can have, by ID. Nil while they are read.
    @State private var offered: [String: String]?

    var body: some View {
        // The page of a removed routine runs once more before it goes.
        if routine.isLive, workspace.isLive { row } else { Color.clear }
    }

    private var row: some View {
        CapabilityFormRow("It can use", detail: RoutinePageText.chosenSkillsDetail) {
            VStack(alignment: .leading, spacing: 4) {
                if let offered { RoutineValueText(Self.text(routine.namedSkillIDs, offered: offered)) }
                if routine.canUseSkillsOfWorkspace, !isArchived {
                    WorkspacePageVerb(RoutinePageText.useSkillsOfWorkspace, action: useSkillsOfWorkspace)
                }
            }
            Spacer(minLength: 8)
            WorkspacePageVerb(WorkspaceSection.capabilities.title, action: openCapabilities).fixedSize()
        }
        .task(id: routine.namedSkillIDs) { await load() }
    }

    static func text(_ ids: [String], offered: [String: String]) -> String {
        let names = ids.compactMap { offered[$0] }
        return RoutinePageText.chosenSkills(
            names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }, missing: ids.count - names.count
        )
    }

    /// The library of plugins is read away from the main actor.
    private func load() async {
        let packIDs = WorkspaceCapabilityActivation.state(of: workspace).packIDs
        let catalog = await RoutineSkillCatalog.load(enabledPackIDs: packIDs)
        guard !Task.isCancelled, workspace.isLive else { return }
        let shared = FetchDescriptor<Skill>(predicate: #Predicate { $0.isGlobal == true })
        let skills = WorkspaceCapabilities.routineSkills(
            in: workspace, globalSkills: (try? modelContext.fetch(shared)) ?? [], catalog: catalog
        )
        offered = Dictionary(skills.map { ($0.id.uuidString, $0.name) }) { first, _ in first }
    }
}
