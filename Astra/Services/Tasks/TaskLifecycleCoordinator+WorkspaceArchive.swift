import Foundation
import SwiftData
import ASTRAModels

/// Archive takes a workspace out of the list and stops its work; Restore puts
/// it back. Both keep every row and file. Deleting it for good is
/// `deleteWorkspace`.
@MainActor
extension TaskLifecycleCoordinator {
    func archiveWork(
        in workspace: Workspace, waitsAtPages: [PersistentIdentifier: TaskPageWait]? = nil
    ) -> WorkspaceArchiveWork {
        let active = (try? TaskTurnRequestRepository.allActiveRequests(in: modelContext)) ?? []
        // A task that waits for the person at its page loses the page.
        let waits = waitsAtPages ?? TaskPages.shared.waits
        let atPage = waits.isEmpty ? [] : workspace.tasks.filter {
            $0.isLive && !$0.isDone && waits[$0.persistentModelID] != nil
        }
        return WorkspaceArchiveWork(in: workspace, turnsInLine: Set(active.map(\.taskID)).union(atPage.map(\.id)))
    }

    /// Returns whether the workspace is archived in the store. When it is not,
    /// it stays in the list and nothing in it was stopped.
    @discardableResult
    func archiveWorkspace(_ workspace: Workspace, at date: Date = Date()) -> Bool {
        guard workspace.isLive else { return false }
        guard !workspace.isArchived else { return true }
        // The date is saved before anything stops, so no routine or chained
        // task can start in between.
        workspace.archivedAt = date
        guard persistWorkspaceChange(workspace, modelContext) else {
            workspace.archivedAt = nil
            auditArchive(workspace, "archive_workspace", failure: "save_failed")
            return false
        }
        let active: Set<UUID>
        do {
            active = Set(try TaskTurnRequestRepository.allActiveRequests(in: modelContext).map(\.taskID))
        } catch {
            return undoArchive(workspace, failure: "active_requests_unreadable")
        }
        let work = WorkspaceArchiveWork(in: workspace, turnsInLine: active)
        let tasks = workspace.tasks.filter(\.isLive)
        let working = tasks.filter { $0.showsWork || active.contains($0.id) }
        guard cancelDurably(working, jobsFirst: false) != nil else {
            return undoArchive(workspace, failure: "cancellation_failed")
        }
        // Cancelled, also the ones that never ran: a draft has no card on the
        // board, and the person must find it again after a restore.
        for task in working where task.showsWork {
            let summary = TaskRunLifecycleService.cancelTask(task, modelContext: modelContext, source: .userAction)
            TaskRunLifecycleService.persist(summary: summary, modelContext: modelContext)
        }
        for task in working {
            _ = RemoteWorkspaceJobMonitor.shared.requestCancellation(task: task, context: modelContext)
        }
        stopRemoteJobs(ofTasksEndedIn: workspace, besides: Set(working.map(\.persistentModelID)))
        auditArchive(workspace, "archive_workspace", fields: [
            "running_tasks": String(work.runningTasks),
            "waiting_tasks": String(work.waitingTasks),
            "routines": String(work.routines)
        ])
        return true
    }

    /// A task that ended can still have a job on another machine. Which ones do
    /// is in the journal of the runs, which grows with every run and is read
    /// away from the main thread, like `RemoteWorkspaceJobMonitorSession` does.
    /// A journal that cannot be read is no reason to keep the workspace in the
    /// list: the job stays in the details of its task, where it can be stopped.
    @discardableResult
    func stopRemoteJobs(ofTasksEndedIn workspace: Workspace, besides asked: Set<PersistentIdentifier> = []) -> Task<Void, Never> {
        let context = modelContext, workspaceID = workspace.persistentModelID
        // A context does not keep its container, and this can outlive the window.
        let container = context.container
        return Task { @MainActor in
            defer { withExtendedLifetime(container) {} }
            guard container.configurations.allSatisfy({ !$0.isStoredInMemoryOnly }) else { return }
            guard let journal = try? await RemoteWorkspaceJobMonitorSession.journal(context: context),
                  let registered = try? RemoteWorkspaceJobMonitorSession.registeredTasks(journal: journal, context: context)
            else { return }
            for task in registered where task.isLive && !asked.contains(task.persistentModelID)
                && task.workspace?.persistentModelID == workspaceID && WorkspaceArchiveGate.refuses(task) {
                _ = RemoteWorkspaceJobMonitor.shared.requestCancellation(task: task, context: context)
            }
        }
    }

    /// Returns whether the workspace is in use again in the store. What
    /// archiving stopped stays stopped: a person starts it again.
    @discardableResult
    func restoreWorkspace(_ workspace: Workspace, at date: Date = Date()) -> Bool {
        guard workspace.isLive else { return false }
        guard let archivedAt = workspace.archivedAt else { return true }
        // A routine whose time passed meanwhile would run at once. It waits
        // for its next time; one that had a single time is off.
        let missed = workspace.schedules.filter { $0.isLive && $0.isEnabled && $0.nextFireDate <= date }
        let before = missed.map { ($0, $0.nextFireDate, $0.updatedAt) }
        for schedule in missed { schedule.advanceNextFireDate() }
        workspace.archivedAt = nil
        guard persistWorkspaceChange(workspace, modelContext) else {
            workspace.archivedAt = archivedAt
            for (schedule, nextFireDate, updatedAt) in before {
                schedule.isEnabled = true
                schedule.nextFireDate = nextFireDate
                schedule.updatedAt = updatedAt
            }
            auditArchive(workspace, "restore_workspace", failure: "save_failed")
            return false
        }
        auditArchive(workspace, "restore_workspace", fields: ["routines_moved_on": String(missed.count)])
        return true
    }

    private func undoArchive(_ workspace: Workspace, failure: String) -> Bool {
        workspace.archivedAt = nil
        let reverted = persistWorkspaceChange(workspace, modelContext)
        auditArchive(workspace, "archive_workspace", failure: reverted ? failure : "\(failure)_and_not_reverted")
        return false
    }

    private func auditArchive(
        _ workspace: Workspace, _ operation: String, failure: String? = nil, fields: [String: String] = [:]
    ) {
        var fields = fields
        fields["operation"] = operation
        fields["workspace_id"] = workspace.id.uuidString
        fields["result"] = failure ?? "saved"
        AppLogger.audit(.workspaceArchiveChanged, category: "UI", fields: fields, level: failure == nil ? .info : .error)
    }
}

private extension AgentTask {
    /// A task that waits for a person keeps its question, unless the run that
    /// asked was still open and its worker is now stopped.
    var showsWork: Bool {
        switch status {
        case .running, .queued: true
        case .pendingUser: runs.contains { $0.status == .running }
        default: false
        }
    }
}
