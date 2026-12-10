import SwiftUI
import ASTRAModels

/// Quiet, persistent metadata below the exact user bubble that owns a durable
/// turn request. State is communicated in words as well as color so waiting
/// remains understandable with Reduce Motion and VoiceOver.
struct TaskTurnMessageLifecycleChip: View {
    let presentation: TaskTurnMessageLifecyclePresentation

    private var tint: Color {
        switch presentation.state {
        case .waitingForWorker, .waitingForResource, .admitted: Stanford.poppy
        case .running: Stanford.lagunita
        case .completed: Stanford.completed
        case .failed: Stanford.failed
        case .cancelled: Stanford.coolGrey
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: presentation.systemImage)
                .font(Stanford.ui(9, weight: .semibold))
            Text(presentation.title)
                .font(Stanford.caption(10).weight(.medium))
            if let detail = presentation.detail, !detail.isEmpty {
                Text("· \(detail)")
                    .font(Stanford.caption(10))
                    .lineLimit(1)
            }
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(tint.opacity(0.10))
        .clipShape(Capsule())
        .accessibilityLabel(presentation.accessibilityLabel)
        .help(presentation.accessibilityLabel)
    }
}

extension TaskMainView {
    /// Turn requests reference their task by a scalar `taskID` (no SwiftData
    /// relationship / synthesized inverse) so V15 stays an additive migration.
    /// Fetch through the repository rather than adding a persisted inverse to
    /// `AgentTask`.
    /// Activity state only ever derives from active requests, so the dock and
    /// composer paths must not pay for the append-only table's full history.
    var taskActiveTurnRequestSnapshots: [TaskTurnRequestSnapshot] {
        (try? TaskTurnRequestRepository.activeRequests(for: task, in: modelContext))?
            .map(\.snapshot) ?? []
    }

    /// Message-chip source, bounded to active requests plus the requests whose
    /// user bubbles are inside the visible transcript window.
    func turnRequestSnapshots(visibleMessageEventIDs: [UUID]) -> [TaskTurnRequestSnapshot] {
        (try? TaskTurnRequestRepository.presentationRequests(
            for: task,
            visibleMessageEventIDs: visibleMessageEventIDs,
            in: modelContext
        ))?.map(\.snapshot) ?? []
    }

    var taskActivityPresentation: TaskActivityPresentation {
        TaskActivityPresentation.resolve(
            taskID: task.id,
            taskStatus: task.status,
            requests: taskActiveTurnRequestSnapshots
        )
    }

    var taskTurnWaitingDockPresentation: TaskDecisionDockPresentation? {
        // Read once: each read fetches the task's active requests and asks
        // which copy owns them, and `body` builds this dock on every pass.
        let activity = taskActivityPresentation
        guard let title = activity.dockTitle,
              let summary = activity.dockSummary else {
            return nil
        }
        // While the turn waits, the task keeps its previous status, so the
        // status-gated Cancel surfaces are unavailable and the composer's stop
        // callback is suppressed by this dock. The dock itself must therefore
        // offer the one way to retract a saved turn before it runs — scoped to
        // this request, not `.stop`, so cancelling a queued follow-up never
        // flips the task's own terminal status.
        let dockRequest = activity.cancellableQueuedRequest
        let cancelAction: TaskDecisionDockAction? = {
            guard taskQueue != nil,
                  let requestID = dockRequest?.id else { return nil }
            let targetsOwnRequest = requestID == activity.request?.id
            return TaskDecisionDockAction(
                kind: .cancelTurnRequest,
                title: targetsOwnRequest ? "Cancel request" : "Cancel queued message",
                systemImage: "xmark.circle",
                payload: requestID.uuidString,
                help: "Cancel this saved message before it runs."
            )
        }()
        // A queued follow-up behind a running run also shows this dock, and
        // any visible dock suppresses the composer's stop control — so a stop
        // must ride along here or it becomes unreachable. `.stopRun` (not
        // `.stop`): the whole-task cancel terminalizes every active request,
        // which would silently break this action's queued-messages promise.
        let stopAction: TaskDecisionDockAction? = {
            guard activity.kind == .running, taskQueue != nil else { return nil }
            return TaskDecisionDockAction(
                kind: .stopRun,
                title: "Stop run",
                systemImage: "stop.circle",
                help: "Stop the active run. Queued messages stay saved."
            )
        }()
        let workspaceAction: TaskDecisionDockAction? = {
            guard taskQueue != nil, activity.kind == .waitingForResource,
                  let dockRequest, [.initial, .followUp, .retry].contains(dockRequest.kind), dockRequest.blockingTaskID != nil else { return nil }
            return TaskDecisionDockAction(kind: .reviewWorkspaceContinuation,
                title: "Review workspace", systemImage: "arrow.triangle.branch",
                payload: dockRequest.id.uuidString,
                help: "See what is using the folder this request waits for, and whether it can start now.")
        }()
        var presentation = TaskDecisionDockPresentation(
            id: "turn-request-\(dockRequest?.id.uuidString ?? task.id.uuidString)",
            icon: activity.sidebarSystemImage ?? "clock",
            tone: activity.kind == .running ? .running : .attention,
            title: title,
            summary: summary,
            metrics: [],
            details: [],
            primaryAction: workspaceAction,
            secondaryActions: [cancelAction, stopAction].compactMap { $0 },
            overflowActions: [],
            prefersExpandedDetails: false
        )
        // Name what the request waits for in the row itself, not only in its tooltip.
        if activity.kind == .waitingForResource, dockRequest?.blockerSummary != title,
           let blocker = activity.blockerDetail {
            presentation.compactMeta = blocker
        }
        return presentation
    }
}
