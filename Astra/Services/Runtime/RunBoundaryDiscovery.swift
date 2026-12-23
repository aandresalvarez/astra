import Foundation
import SwiftData
import ASTRACore
import ASTRALogging
import ASTRAModels
import ASTRAPersistence

/// Everything a finished run left for the user to decide, collected in one pass.
///
/// A run can leave several kinds of unfinished business behind, and none
/// announces itself over the stream. The agent can stage a connector write that
/// only the app may send. The agent can ask for a GitHub change that the task's
/// level asks the user about first. And the agent can reach for a brokered
/// connector whose saved credentials this turn's wording did not unseal, which
/// is the run asking for something the launch had no way to know it would want.
///
/// All are found by looking, once, at the boundary. Once because a scan on
/// every dock rebuild would put filesystem work inside a SwiftUI view body, and
/// at the boundary because that is the first moment the run is done producing
/// them. They are collected together so the worker has one place to call and one
/// place to persist, rather than each new kind of unfinished business costing
/// another branch in the outcome path.
@MainActor
enum RunBoundaryDiscovery {
    /// `policyLevel` is the user-facing level the run launched with: it decides
    /// whether what the run left behind is asked about or done (see
    /// `ExternalActionPolicy`), so switching the task's level afterwards
    /// changes nothing the run already produced. Nothing here leaves the
    /// machine: staged writes wait in the dock for the user's review.
    /// `runFinishedCleanly` decides whether Auto may allow a connector the run
    /// reached for; it defaults to false, so a caller that cannot say offers.
    static func recordWhatTheRunLeftForTheUser(
        task: AgentTask,
        run: TaskRun,
        modelContext: ModelContext,
        policyLevel: AgentPolicyLevel = .review,
        runFinishedCleanly: Bool = false
    ) {
        let discovered = ConnectorMutationDiscovery.recordStagedMutations(
            task: task,
            run: run,
            modelContext: modelContext
        )
        // Saved here rather than left to `finalizeAndPersist`. A successful run
        // goes on to tests, an AI check, baseline verification, and a handoff
        // scan, all of them `await`s that can run for minutes — and until the
        // save these events exist only in the `ModelContext`. If ASTRA exits
        // during one of them the agent has already been told the proposal was
        // staged, but the durable pending event is gone, and nothing rescans the
        // directory at startup: the proposal stays invisible until some later
        // run happens to finish. The write is on disk; this is what makes the
        // record of it match.
        if !discovered.isEmpty {
            let persisted = WorkspacePersistenceCoordinator.saveAndAutoExport(
                workspace: task.workspace,
                modelContext: modelContext,
                taskID: task.id,
                auditFields: [
                    "operation": "connector_mutation_discovery",
                    "count": String(discovered.count)
                ]
            )
            if !persisted {
                AppLogger.audit(.dataStoreRecovered, category: "Worker", taskID: task.id, fields: [
                    "operation": "connector_mutation_discovery_unpersisted",
                    "count": String(discovered.count)
                ], level: .error)
            }
        }
        // What the agent did outside the machine with its own tools, read from
        // its tool calls. Auto only: in Ask the run guard asked before each one.
        if !AgentExternalActionObserver.recordObservedActions(
            task: task,
            run: run,
            modelContext: modelContext,
            policyLevel: policyLevel
        ).isEmpty {
            WorkspacePersistenceCoordinator.saveAndAutoExport(
                workspace: task.workspace,
                modelContext: modelContext,
                taskID: task.id,
                auditFields: ["operation": "agent_external_action_observed"]
            )
        }
        if WorkspaceContainerToolList.recordHostCommands(task: task, run: run, modelContext: modelContext) {
            WorkspacePersistenceCoordinator.saveAndAutoExport(
                workspace: task.workspace, modelContext: modelContext, taskID: task.id,
                auditFields: ["operation": "workspace_host_command_marked"]
            )
        }
        // Persists itself, for the same reason: an approval offer the user never
        // sees is a connector that stays sealed with no way to unseal it.
        BrokeredCredentialApprovalDiscovery.recordWithheldCredentialRequests(
            task: task,
            run: run,
            modelContext: modelContext,
            policyLevel: policyLevel,
            runFinishedCleanly: runFinishedCleanly
        )
        // The GitHub changes the agent asked for where the level asks first:
        // each was answered "the user will be asked", and this is the asking.
        // One card for all of them, bound to the run so that allowing it
        // continues the turn. Last, because the dock shows the latest request
        // and this one holds the turn. Persists itself.
        if ExternalActionPolicy.asksUser(for: .githubComment, level: policyLevel) {
            GitHubChangeApproval.offerPendingRequests(task: task, run: run, modelContext: modelContext)
        }
    }
}
