import SwiftUI
import ASTRACore

/// Which agent and model a routine uses: the ones of a new task, or one of the
/// models that the composer lists.
struct RoutineAgentMenu: View {
    let agent: RoutineAgent
    let choose: (RoutineAgent) -> Void
    let chooseTyped: (AgentRuntimeID, String) -> Void
    @State private var typingFor: AgentRuntimeID?
    @State private var typedModel = ""
    @EnvironmentObject private var settings: AppSettingsSnapshotStore
    @Environment(\.isWorkspaceArchived) private var isArchived

    var body: some View {
        let cache = settings.runtimeSettings.runtimeModelCache
        let title = Self.title(agent, cache: cache)
        if isArchived {
            RoutineValueText(title)
        } else {
            AppMenu(name: RoutinePageText.agent) {
                RoutineAgentChoices(agent: agent, cache: cache, choose: choose, type: type)
            } label: {
                MenuFieldLabel(title, size: 13)
            }
            .menuFieldStyle()
            .fixedSize()
            .accessibilityLabel(RoutinePageText.agent)
            .accessibilityValue(title)
            .appAlert(item: $typingFor) { runtime in
                AppAlert(
                    RoutinePageText.otherModelTitle(runtime.displayName), RoutinePageText.otherModelDetail,
                    field: .init(name: RoutinePageText.modelID, text: $typedModel)
                ) {
                    AppAlertButton.cancel
                    AppAlertButton(RoutinePageText.useModel) {
                        let model = typedModel.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !model.isEmpty { chooseTyped(runtime, model) }
                    }
                }
            }
        }
    }

    private func type(for runtime: AgentRuntimeID) {
        if case .fixed(runtime, let model) = agent { typedModel = model } else { typedModel = "" }
        typingFor = runtime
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
    let type: (AgentRuntimeID) -> Void

    var body: some View {
        Toggle(RoutinePageText.asInNewTasks, isOn: isChosen(.asInNewTasks))
        MenuDivider()
        ForEach(AgentRuntimeAdapterRegistry.runtimeIDs, id: \.self) { runtime in
            MenuGroup(runtime.displayName) {
                models(of: runtime)
                MenuDivider()
                Button(RoutinePageText.otherModel) { type(runtime) }
            }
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
