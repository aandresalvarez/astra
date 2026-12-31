import AppKit
import SwiftData
import SwiftUI
import ASTRACore
import ASTRAModels

/// The notice above the composer of Overview and the board. Nothing, and no
/// space, when no capability of the workspace needs the person.
struct CapabilityRepairComposerNotice: View {
    let workspace: Workspace
    @Environment(\.capabilityAttention) private var attention

    var body: some View {
        if workspace.isLive, let attention, let problem = attention.composerNotice(in: workspace.id) {
            CapabilityRepairNotice(problem: problem, place: .composer) {
                attention.hide(problem, in: workspace.id)
            }
            // Another problem is another notice, with empty fields.
            .id(problem.id)
            // The composer below has a margin of its own above its card.
            .frame(maxWidth: WorkspacePageLayout.columnWidth)
            .padding(.horizontal, WorkspacePageLayout.horizontalPadding)
            .frame(maxWidth: .infinity)
        }
    }
}

/// The notice of a task that stopped because of a capability. It takes the
/// place of the message about a failed run.
struct CapabilityRepairTaskNotice: View {
    let stop: CapabilityStop
    let task: AgentTask
    let onRetry: () -> Void
    let onResume: () -> Void

    @Environment(\.capabilityAttention) private var attention
    @Environment(\.openCapabilitiesPage) private var openCapabilitiesPage
    @Environment(\.modelContext) private var modelContext

    var body: some View {
        if task.isLive, let attention {
            notice(attention.notice(for: stop))
                // The margin of the composer's card below it.
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .task(id: stop) { await attention.opened(stop, modelContext: modelContext) }
        }
    }

    @ViewBuilder
    private func notice(_ notice: CapabilityAttentionModel.TaskNotice) -> some View {
        switch notice {
        case .problem(let problem):
            CapabilityRepairNotice(problem: problem, place: .task(isStarted: isStarted), prepare: prepare)
                .id(problem.id)
        case .works(let name):
            card("\(name) works again", "Resume to continue this task.", mark: .done, button: "Resume", action: resume)
        case .canTryAgain:
            card(
                isStarted ? "This task stopped here" : "This task did not start",
                "A capability was not ready. Resume to try again.", mark: .attention, button: "Resume", action: resume)
        case .unclear:
            card(
                "A capability of this task needs you", effect, mark: .attention,
                button: openCapabilitiesPage == nil ? nil : "Open capabilities"
            ) { openCapabilitiesPage?() }
        case .checking(let name):
            card(
                name.map { "\($0) was not ready" } ?? "A capability was not ready",
                "\(effect) ASTRA checks what it needs.", mark: .checking, button: nil) {}
        }
    }

    private func card(
        _ title: String, _ detail: String, mark: CapabilityRepairMark, button: String?, action: @escaping () -> Void
    ) -> some View {
        CapabilityRepairCard(words: CapabilityRepairWords(title, detail), mark: mark) {
            if let button { CapabilityRepairPrimaryButton(button, action: action) }
        } below: {}
    }

    private var isStarted: Bool { !stop.reason.isBeforeLaunch || task.hasProviderSession }
    private var effect: String { isStarted ? "This task stopped here." : "This task did not start." }

    /// A run that stopped at its sign-in can have used other settings than the
    /// ones of this Mac. That is worked out when the person asks for it.
    private var prepare: (@MainActor () async -> RepairAction?)? {
        guard stop.signInProblem != nil else { return nil }
        return { [stop, task] in
            guard task.isLive else { return nil }
            return await TaskRunStopEvidence.signInRepair(events: stop.events, runID: stop.runID, task: task)
        }
    }

    private func resume() {
        switch CapabilityResume(reason: stop.reason, hasProviderSession: task.hasProviderSession) {
        case .retry: onRetry()
        case .resume: onResume()
        }
    }
}

/// How a stopped task goes on. A stop before the launch did not deliver the
/// message of the person, and only a retry sends it again.
enum CapabilityResume: Equatable {
    case retry, resume

    init(reason: CapabilityStopReason, hasProviderSession: Bool) {
        self = reason.isBeforeLaunch || !hasProviderSession ? .retry : .resume
    }
}

private struct OpenCapabilitiesPageKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    /// Shows the Capabilities page of the workspace on screen.
    var openCapabilitiesPage: (() -> Void)? {
        get { self[OpenCapabilitiesPageKey.self] }
        set { self[OpenCapabilitiesPageKey.self] = newValue }
    }
}

/// Checks the workspace on screen: when it opens, when something is turned on
/// or off in it, when a key or a connection changes, and when the person comes
/// back to ASTRA. It is a view of its own, so that none of this draws the
/// header again.
struct CapabilityAttentionFeed: View {
    let workspace: Workspace
    @Environment(\.capabilityAttention) private var attention

    var body: some View {
        if workspace.isLive {
            Color.clear
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
                .onAppear { attention?.appeared(workspace) }
                .onDisappear { attention?.disappeared(workspace) }
                .onChange(of: WorkspaceCapabilityActivation.state(of: workspace)) {
                    attention?.recheck(workspace, isForced: true)
                }
                .onChange(of: workspace.isArchived) { attention?.recheck(workspace, isForced: true) }
                .onReceive(Self.catalogChanged) { _ in attention?.recheck(workspace, isForced: true) }
                .onReceive(Self.appBecameActive) { _ in attention?.recheck(workspace) }
                // `onAppear` runs once for one identity, whatever it shows.
                .id(ObjectIdentifier(workspace))
        }
    }

    private static let catalogChanged = NotificationCenter.default
        .publisher(for: .capabilityCatalogPersistenceChanged).receive(on: DispatchQueue.main)
    private static let appBecameActive = NotificationCenter.default
        .publisher(for: NSApplication.didBecomeActiveNotification)
}

/// Says on a tab or in a list that a capability needs the person.
struct CapabilityRepairMarkView: View {
    static let help = "A capability needs you"

    var body: some View {
        Image(systemName: CapabilityRepairMark.attention.symbolName)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Stanford.poppy)
            .help(Self.help)
            .accessibilityLabel(Self.help)
    }
}
