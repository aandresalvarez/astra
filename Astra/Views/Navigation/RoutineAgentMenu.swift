import SwiftUI
import ASTRACore

/// Which agent and model a routine uses: the ones of a new task, or one of the
/// models that the composer lists.
struct RoutineAgentMenu: View {
    let agent: RoutineAgent
    let choose: (RoutineAgent) -> Void
    @EnvironmentObject private var settings: AppSettingsSnapshotStore
    @Environment(\.isWorkspaceArchived) private var isArchived

    var body: some View {
        let cache = settings.runtimeSettings.runtimeModelCache
        let title = Self.title(agent, cache: cache)
        if isArchived {
            RoutineValueText(title)
        } else {
            Menu(title) { RoutineAgentChoices(agent: agent, cache: cache, choose: choose) }
                .fixedSize()
                .accessibilityLabel(RoutinePageText.agent)
                .accessibilityValue(title)
        }
    }

    static func title(_ agent: RoutineAgent, cache: RuntimeModelAvailabilityCache) -> String {
        guard case .fixed(let runtime, let model) = agent else { return RoutinePageText.asInNewTasks }
        guard !model.isEmpty else { return runtime.displayName }
        let name = RuntimeModelMenuOptionPresentation(model: model, runtime: runtime, cache: cache).compactTitle
        return "\(runtime.displayName), \(name)"
    }
}

/// A view of its own, so that the models are listed when the menu opens.
private struct RoutineAgentChoices: View {
    let agent: RoutineAgent
    let cache: RuntimeModelAvailabilityCache
    let choose: (RoutineAgent) -> Void

    var body: some View {
        Toggle(RoutinePageText.asInNewTasks, isOn: isChosen(.asInNewTasks))
        Divider()
        ForEach(AgentRuntimeAdapterRegistry.runtimeIDs, id: \.self) { runtime in
            Menu(runtime.displayName) { models(of: runtime) }
        }
    }

    private func models(of runtime: AgentRuntimeID) -> some View {
        let catalog = catalog(for: runtime)
        return ForEach(catalog.rows(for: runtime)) { row in
            Toggle(row.title, isOn: Binding(
                get: { row.isSelected },
                set: { _ in choose(.fixed(runtime, model: catalog.modelID(forRow: row.id, runtime: runtime))) }
            ))
        }
    }

    private func catalog(for runtime: AgentRuntimeID) -> ModelSelectorCatalog {
        guard case .fixed(let current, let model) = agent, current == runtime else {
            // A runtime that is not the current one has no selected row.
            let other = AgentRuntimeAdapterRegistry.runtimeIDs.first { $0 != runtime } ?? runtime
            return ModelSelectorCatalog(cache: cache, currentRuntime: other, currentModel: "")
        }
        return ModelSelectorCatalog(cache: cache, currentRuntime: current, currentModel: model)
    }

    private func isChosen(_ choice: RoutineAgent) -> Binding<Bool> {
        Binding(get: { agent == choice }, set: { _ in choose(choice) })
    }
}
