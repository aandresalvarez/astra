import Foundation
import SwiftData
import ASTRAModels

/// Read-only presentation of the protected execution owner. UI approval cannot
/// substitute for a cleanup receipt or mutate recovery authority.
enum RuntimeRecoveryPresentation {
    /// What the protected journal tells the decision dock about one task.
    ///
    /// `TaskMainView` keeps one, refreshed off the main actor when the
    /// journal, the task's runs or its turn requests change (see
    /// `TaskMainViewRecoveryJournal.swift`), so `body` reads no receipt.
    /// Display only: Retry, Resume and admission each read the journal again,
    /// under its lock, before they act.
    struct Projection: Equatable, Sendable {
        /// The latest run, stopped before launch by a provider-resource block,
        /// that switching to another provider may retry.
        struct BlockedRun: Equatable, Sendable {
            let id: UUID
            let runtimeID: String?

            @MainActor
            init(_ run: TaskRun) {
                id = run.id
                runtimeID = run.runtimeID
            }
        }

        var blockedMessage: String?
        var retryableBlockedRun: BlockedRun?
    }

    /// Evaluates the same rules as `blockedMessage` and
    /// `RuntimeProviderResourceRegistry.retryableBlockedRun` against `journal`,
    /// without opening a receipt. Still reads the task's runs, events and turn
    /// requests from `context`, so it runs on the main actor.
    @MainActor static func projection(task: AgentTask, context: ModelContext,
                                      journal: RuntimeExecutionOwnerJournalSnapshot) -> Projection {
        Projection(
            blockedMessage: blockedMessage(task: task, context: context, journal: journal),
            retryableBlockedRun: RuntimeProviderResourceRegistry.retryableBlockedRun(
                task: task, context: context, journal: journal).map(Projection.BlockedRun.init)
        )
    }

    /// Reads the journal on the calling thread first. A view reads its
    /// `Projection` instead.
    @MainActor static func blockedMessage(task: AgentTask, context: ModelContext) -> String? {
        guard task.status != .running else { return nil }
        return blockedMessage(task: task, context: context, journal: .read(task: task, context: context))
    }

    @MainActor static func blockedMessage(task: AgentTask, context: ModelContext,
                                          journal: RuntimeExecutionOwnerJournalSnapshot) -> String? {
        guard task.status != .running else { return nil }
        do {
            guard let record = try RuntimeExecutionOwner.existing(task: task, context: context, journal: journal) else {
                return RuntimeExecutionOwner.requiresExistingReceipt(task)
                    ? "The saved execution receipt is missing. ASTRA cannot verify that earlier work stopped, so new work and recovery are blocked."
                    : nil
            }
            if RuntimeCompletedUserTurnContinuation.hasSettledTurn(record, task: task, context: context, journal: journal)
                || RuntimeCompletedUserTurnContinuation.hasUnlaunchedPreparation(record, task: task, context: context,
                                                                                 journal: journal) { return nil }
            // Historical resource release is not authority to retry this task.
            guard !record.canReplace, !record.canRecoverPreparation else { return providerResourceMessage(task: task) }
            let inspection = try RuntimeExecutionOwner.inspection(task: task, context: context, journal: journal)
            // A connected interactive ask retains its normal permission UI.
            guard inspection?.canReconnect != true else { return nil }
            return inspection?.message
        } catch {
            return "The saved execution owner could not be read. New work remains blocked until its state can be verified."
        }
    }

    /// The latest run records why this task never launched. A manual check can
    /// re-evaluate the gate, but rendering the explanation never retries it.
    @MainActor private static func providerResourceMessage(task: AgentTask) -> String? {
        guard let run = task.runs.max(by: { $0.startedAt < $1.startedAt }),
              run.status == .failed,
              run.stopReason == RuntimeProviderResourceRegistry.Block.stopReason else { return nil }
        return task.events.filter { $0.run?.id == run.id && $0.type == "error" }
            .max(by: { $0.timestamp < $1.timestamp })?.payload
    }

    /// A live permission request keeps priority over a queued message. When
    /// recovery is blocked, that permission belongs to an execution we cannot
    /// reconnect to; preserve the saved message's cancellation controls instead.
    ///
    /// A provider reservation that stopped an earlier launch is a launch-time
    /// gate. It is checked again when this request starts and is not why the
    /// request waits now, so it must not relabel the wait as blocked recovery.
    static func queuedRequestDock(
        _ waiting: TaskDecisionDockPresentation?,
        hasOpenApprovalRequest: Bool,
        blockedMessage savedMessage: String?,
        isLaunchGate: Bool = false,
        timeoutRecoveryRunID: UUID? = nil
    ) -> TaskDecisionDockPresentation? {
        let blockedMessage = isLaunchGate ? nil : savedMessage
        guard let waiting, !hasOpenApprovalRequest || blockedMessage != nil else { return nil }
        var dock = waitingDock(waiting, blockedMessage: blockedMessage)
        if blockedMessage != nil, let timeoutRecoveryRunID {
            dock.secondaryActions.insert(TaskDecisionDockPresentation.checkTimedOutRun(timeoutRecoveryRunID), at: 0)
        }
        return dock
    }

    /// Keep the saved request's cancellation controls while explaining why its
    /// admission cannot proceed. The journal remains the only launch authority.
    static func waitingDock(_ waiting: TaskDecisionDockPresentation, blockedMessage: String?) -> TaskDecisionDockPresentation {
        guard let blockedMessage else { return waiting }
        var presentation = waiting
        presentation.title = "Recovery blocked"
        presentation.icon = "lock.fill"
        presentation.tone = .attention
        presentation.summary = "Your message is saved. " + blockedMessage
        presentation.compactMeta = "Previous execution unverified"
        presentation.details.insert(.init(id: "recovery-blocked", title: "Why this request waits",
            summary: blockedMessage, systemImage: "lock.fill", tone: .attention), at: 0)
        return presentation
    }
}
