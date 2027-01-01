import Foundation
import SwiftData
import ASTRACore
import ASTRAPersistence

@Observable @MainActor
final class AppRuntimeController {
    let taskQueue: TaskQueue
    let taskScheduler: TaskScheduler
    let pluginCatalog: PluginCatalog
    let preflightCache: PreflightCache
    let capabilityAttention: CapabilityAttentionModel
    /// One for all windows: the store of the checks tells one listener.
    let capabilityDirectory = CapabilityDirectory()

    private var hasStartedThreadTitleBackfill = false
    private var hasRunStoreMaintenance = false

    init(
        poolSize: Int = UserDefaults.standard.object(forKey: "workerPoolSize") as? Int ?? 3,
        taskQueue: TaskQueue? = nil,
        taskScheduler: TaskScheduler? = nil,
        pluginCatalog: PluginCatalog? = nil,
        preflightCache: PreflightCache? = nil
    ) {
        self.taskQueue = taskQueue ?? TaskQueue(poolSize: poolSize, workerFactory: Self.makeProductionWorker)
        self.taskScheduler = taskScheduler ?? TaskScheduler()
        self.pluginCatalog = pluginCatalog ?? PluginCatalog()
        self.preflightCache = preflightCache ?? PreflightCache()
        capabilityAttention = CapabilityAttentionModel(cache: self.preflightCache)
    }

    /// The one place a worker opts into the shared launch-readiness cache.
    private static func makeProductionWorker() -> AgentRuntimeWorker {
        let worker = AgentRuntimeWorker()
        worker.launchReadinessCache = .shared
        return worker
    }

    func applySettings(
        claudePath: String,
        copilotPath: String,
        providerSettings: AgentRuntimeProviderSettings = RuntimeProviderSettingsStore.settings(),
        defaultRuntimeID: String,
        timeoutSeconds: Int,
        validationModel: String,
        skipPermissions: Bool,
        defaultPolicyLevelRaw: String
    ) {
        let runtime = AgentRuntimeAdapterRegistry.registeredRuntime(rawValue: defaultRuntimeID)
        taskQueue.applySettings(
            claudePath: claudePath.isEmpty ? nil : claudePath,
            copilotPath: copilotPath.isEmpty ? nil : copilotPath,
            copilotHome: CopilotCLIRuntime.channelHome(),
            providerSettings: providerSettings,
            defaultRuntimeID: runtime,
            timeoutSeconds: TimeInterval(timeoutSeconds),
            validationModel: validationModel,
            skipPermissions: skipPermissions,
            defaultPolicyLevelRaw: defaultPolicyLevelRaw
        )
    }

    func startScheduler(modelContext: ModelContext) {
        taskScheduler.start(modelContext: modelContext, taskQueue: taskQueue)
    }

    func loadPluginCatalog() {
        pluginCatalog.loadApprovedCapabilities()
    }

    /// Store-lifetime teardown boundary used by application termination and
    /// tests that replace a model container. The store must remain retained
    /// until every queue-owned coroutine has returned.
    @discardableResult
    func shutdown() async -> Bool {
        // Cancellation persistence is the commit point for shutdown.  If it
        // fails, AppKit keeps the process alive and scheduled work must remain
        // live too; stopping the scheduler before that failure would leave a
        // session that can never fire schedules again.
        let cancellationIsDurable = await taskQueue.cancelAllAndWait()
        if cancellationIsDurable {
            taskScheduler.stop()
        }
        return cancellationIsDurable
    }

    /// One-time-per-launch task-store housekeeping: prune abandoned low-signal
    /// drafts and remove duplicate session imports, then, off the main actor,
    /// retire artifact rows of files inside generated dependency folders and,
    /// once that is done, rows a folder scan added for files no turn made.
    /// Skipped during seeded UI test launches so fixtures stay deterministic.
    func runStoreMaintenanceIfNeeded(modelContext: ModelContext, isUITestingSeededLaunch: Bool) {
        guard !hasRunStoreMaintenance, !isUITestingSeededLaunch else { return }
        hasRunStoreMaintenance = true
        TaskStoreMaintenance.runStartupMaintenance(modelContext: modelContext)
        let dependencies = GeneratedDependencyArtifactRetirement.retireInBackground(container: modelContext.container)
        FolderSweepArtifactRetirement.retireInBackground(container: modelContext.container, after: dependencies)
    }

    func backfillThreadTitlesIfNeeded(
        coordinator: TaskLifecycleCoordinator,
        claudePath: String,
        copilotPath: String,
        providerSettings: AgentRuntimeProviderSettings = RuntimeProviderSettingsStore.settings(),
        defaultRuntimeID: String,
        validationModel: String,
        isUITestingSeededLaunch: Bool
    ) {
        guard !hasStartedThreadTitleBackfill, !isUITestingSeededLaunch else { return }
        hasStartedThreadTitleBackfill = true
        coordinator.backfillGeneratedThreadTitles(
            claudePath: claudePath,
            copilotPath: copilotPath,
            providerSettings: providerSettings,
            defaultRuntimeID: defaultRuntimeID,
            model: validationModel
        )
    }
}
