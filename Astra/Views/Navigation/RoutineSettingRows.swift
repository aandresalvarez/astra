import SwiftUI
import ASTRAModels

/// The rows of "How it runs". A new routine and an open one have the same.
/// Where nothing can be changed, each says its value as text.
struct RoutineWhenRow: View {
    @Binding var timing: RoutineTiming
    let words: RoutineWords
    /// Why the times in the fields are not saved.
    var error: String?
    @Environment(\.isWorkspaceArchived) private var isArchived

    var body: some View {
        CapabilityFormRow("When", detail: RoutinePageText.whenDetail, isFirst: true) {
            if isArchived {
                RoutineValueText(words.when(timing))
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    RoutineWhenFields(timing: $timing)
                    if let error { CapabilityErrorText(error) }
                }
            }
        }
    }
}

struct RoutineAnswersRow: View {
    @Binding var answers: RoutineAnswers
    /// A new routine that repeats a task goes on in that task.
    var repeatsTask = false
    @Environment(\.isWorkspaceArchived) private var isArchived

    var body: some View {
        CapabilityFormRow("Answers go to", detail: RoutinePageText.answersDetail(answers, repeatsTask: repeatsTask)) {
            if isArchived {
                RoutineValueText(RoutinePageText.choice(answers, repeatsTask: repeatsTask))
            } else {
                Picker("Answers go to", selection: $answers) {
                    ForEach([RoutineAnswers.sameTask, .newTaskEachTime], id: \.self) {
                        Text(RoutinePageText.choice($0, repeatsTask: repeatsTask)).tag($0)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
            }
        }
    }
}

/// What is on in the workspace, for a routine without a list of its own.
struct RoutineCanUseRow: View {
    /// Nil while they are read.
    let capabilities: [WorkspaceHomeCapabilityRow]?
    let getsWrittenSkills: Bool
    let openCapabilities: () -> Void
    static let limit = 5

    var body: some View {
        CapabilityFormRow("It can use", detail: RoutinePageText.canUseDetail(withWrittenSkills: getsWrittenSkills)) {
            if let capabilities {
                if capabilities.isEmpty { RoutineValueText(RoutinePageText.nothingIsOn) } else { marks(capabilities) }
            }
            Spacer(minLength: 8)
            WorkspacePageVerb(WorkspaceSection.capabilities.title, action: openCapabilities).fixedSize()
        }
    }

    private func marks(_ capabilities: [WorkspaceHomeCapabilityRow]) -> some View {
        let split = CapabilityWorkspaceTiles.split(capabilities.count, limit: Self.limit)
        return HStack(spacing: 6) {
            ForEach(capabilities.prefix(split.tiles)) { capability in
                CapabilityLogoTile(
                    CapabilityMark(capabilityID: capability.id, name: capability.name, symbolName: capability.icon), size: 26
                )
                .help(capability.name)
            }
            if split.rest > 0 {
                Text("+\(split.rest)")
                    .font(Stanford.ui(12))
                    .foregroundStyle(Stanford.textSecondary)
                    .help(capabilities.dropFirst(split.tiles).map(\.name).joined(separator: "\n"))
            }
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(capabilities.map(\.name).joined(separator: ", "))
    }
}

struct RoutineValueText: View {
    private let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(Stanford.ui(13))
            .foregroundStyle(Stanford.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
