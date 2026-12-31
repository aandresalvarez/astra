import Foundation
import ASTRACore
import ASTRAModels

/// The agent, the model and the effort of one run.
@MainActor
struct RoutineRunAgent: Equatable {
    let runtime: AgentRuntimeID
    let model: String
    /// Nil lets the provider decide.
    let reasoningEffort: String?

    /// A routine with an agent of its own keeps it. Any other one gets what a
    /// new task gets from the settings of today, not of the day it was made.
    init(for routine: TaskSchedule, defaults: UserDefaults = .standard) {
        switch routine.agent {
        case .fixed(let runtime, let model):
            self.init(runtime: runtime, model: model, reasoningEffort: routine.reasoningEffort)
        case .asInNewTasks:
            self = Self.ofNewTask(defaults: defaults)
        }
    }

    private init(runtime: AgentRuntimeID, model: String, reasoningEffort: String?) {
        self.runtime = runtime
        self.model = model
        self.reasoningEffort = reasoningEffort
    }

    /// The same source and the same rules as the composer of a new task.
    static func ofNewTask(defaults: UserDefaults = .standard) -> RoutineRunAgent {
        let settings = RuntimeSettingsSnapshotStore.runtimeSnapshot(defaults: defaults)
        let worker = newTaskProfile(settings: settings, defaults: defaults)
        return RoutineRunAgent(
            runtime: worker.runtime,
            model: worker.model,
            reasoningEffort: effort(for: worker.model, runtime: worker.runtime, settings: settings)
        )
    }

    /// An agent that a person chooses for a routine, with a model it has and
    /// the effort that the composer would show for it.
    static func chosen(_ runtime: AgentRuntimeID, model: String, defaults: UserDefaults = .standard) -> RoutineRunAgent {
        let settings = RuntimeSettingsSnapshotStore.runtimeSnapshot(defaults: defaults)
        let model = RuntimeModelAvailability.normalizedModel(model, for: runtime, cache: settings.runtimeModelCache)
        return RoutineRunAgent(
            runtime: runtime, model: model, reasoningEffort: effort(for: model, runtime: runtime, settings: settings)
        )
    }

    func isSameAgent(_ runtime: AgentRuntimeID, model: String) -> Bool {
        self.runtime == runtime && self.model == model
    }

    static func tokenBudgetOfNewTask(defaults: UserDefaults = .standard) -> Int {
        newTaskProfile(settings: RuntimeSettingsSnapshotStore.runtimeSnapshot(defaults: defaults), defaults: defaults).tokenBudget
    }

    private static func newTaskProfile(settings: RuntimeSettingsSnapshot, defaults: UserDefaults) -> TaskRoleProfile {
        TaskRoleProfileStore.selection(
            for: .worker,
            defaultRuntimeID: settings.defaultRuntime.rawValue,
            defaultModel: settings.normalizedDefaultModel,
            defaultBudget: settings.defaultBudget,
            defaultPolicyLevelRaw: settings.defaultPolicyLevelRaw,
            providerSettings: settings.providerSnapshot.providerSettings,
            cache: settings.runtimeModelCache,
            defaults: defaults
        ).profile
    }

    /// Empty is a choice too: it lets the provider decide, and it is not turned
    /// into the effort that a model recommends.
    private static func effort(
        for model: String, runtime: AgentRuntimeID, settings: RuntimeSettingsSnapshot
    ) -> String? {
        guard !settings.defaultReasoningEffort.isEmpty else { return nil }
        return settings.normalizedDefaultReasoningEffort(for: model, runtime: runtime)
    }
}
