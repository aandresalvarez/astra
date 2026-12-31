import SwiftData
import SwiftUI
import ASTRACore
import ASTRAModels

private struct CapabilityAttentionKey: EnvironmentKey {
    static let defaultValue: CapabilityAttentionModel? = nil
}

extension EnvironmentValues {
    /// Which capabilities need the person. Nil in a window without workspace
    /// navigation: then nothing about it is shown.
    var capabilityAttention: CapabilityAttentionModel? {
        get { self[CapabilityAttentionKey.self] }
        set { self[CapabilityAttentionKey.self] = newValue }
    }
}

/// One thing that is broken, and the button that repairs it. All steps happen
/// inside of it, and it is the same in every place.
///
/// The step is in the model and not here, so another page can come and go while
/// the person signs in.
struct CapabilityRepairNotice: View {
    typealias Place = CapabilityRepairPlace

    let problem: CapabilityProblem
    let place: Place
    /// Hides the notice. Only above the composer of a workspace.
    var onHide: (() -> Void)?
    /// Opens the page of what is broken, from a list of them.
    var onOpen: (() -> Void)?
    /// The repair as the stopped run needs it, worked out when the person asks.
    var prepare: (@MainActor () async -> RepairAction?)?

    @Environment(\.capabilityAttention) private var attention
    @Environment(\.modelContext) private var modelContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        problem: CapabilityProblem, place: Place, onHide: (() -> Void)? = nil, onOpen: (() -> Void)? = nil,
        prepare: (@MainActor () async -> RepairAction?)? = nil
    ) {
        self.problem = problem
        self.place = place
        self.onHide = onHide
        self.onOpen = onOpen
        self.prepare = prepare
    }

    var body: some View {
        let step = attention?.step(of: problem) ?? .ask
        let words = CapabilityRepairWords(problem: problem, step: step, place: place)
        CapabilityRepairCard(
            words: words, mark: CapabilityRepairMark(step: step), isRow: place == .row, onOpen: onOpen
        ) {
            trailing(step: step, words: words)
        } below: {
            if step == .confirm { confirm }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: step)
    }

    @ViewBuilder
    private func trailing(step: CapabilityRepairStep, words: CapabilityRepairWords) -> some View {
        if step.isChecking {
            CapabilityRepairCancelButton { attention?.cancel(problem) }
        } else if problem.need == .access, let folder = problem.folder, !step.isDone {
            // It has steps of its own: a code to enter on the web page.
            GitHubRepositoryAccessRepairButton(workingDirectory: folder) { [attention, problem] in
                attention?.succeed(problem)
            }
        } else if let button = words.button {
            CapabilityRepairPrimaryButton(button) { attention?.begin(problem) }
        }
        if step == .ask, let onHide { CapabilityRepairHideButton(action: onHide) }
    }

    @ViewBuilder private var confirm: some View {
        if problem.need == .key || problem.need == .keyUnreadable {
            CapabilityRepairKeyForm(fields: problem.fields) {
                attention?.cancel(problem)
            } onSave: { values in
                attention?.saveKeys(values, for: problem, modelContext: modelContext)
            }
        } else if let command = problem.shownCommand {
            CapabilityRepairConfirmRow(
                title: problem.repair?.executionCommand == nil ? "Open page" : "Run in Terminal",
                minimumInputWidth: 170,
                onCancel: { attention?.cancel(problem) },
                onConfirm: { attention?.run(problem, prepare: prepare) },
                input: { CapabilityRepairCommand(command: command) }
            )
        }
    }
}
