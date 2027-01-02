import SwiftData
import SwiftUI

/// The last runs of a routine, the newest first. Each one opens the task that
/// has its answer.
struct RoutineRunsPart: View {
    let runs: [RoutineRun]
    let answers: RoutineAnswers
    /// For a routine whose runs are gone, or not read yet.
    let ranBefore: Date?
    let stop: RoutineStop?
    let words: RoutineWords
    let open: (PersistentIdentifier) -> Void

    var body: some View {
        CapabilityPart(RoutinePageText.runs, detail: runs.isEmpty ? "" : RoutinePageText.runsDetail(answers)) {
            if runs.isEmpty {
                Text(ranBefore.map { "Last run: \(words.past($0))" } ?? RoutinePageText.noRuns)
                    .font(Stanford.ui(15))
                    .foregroundStyle(Stanford.textSecondary)
                    .frame(minHeight: 46)
            }
            ForEach(runs) { run in
                if run.id != runs.first?.id { Divider().padding(.leading, 32) }
                RoutineRunRow(
                    run: run, date: words.past(run.date),
                    sentence: RoutineRunLook.sentence(of: run, stop: run.id == runs.first?.id ? stop : nil), open: open
                )
            }
        }
    }
}

private struct RoutineRunRow: View {
    let run: RoutineRun
    let date: String
    let sentence: String
    let open: (PersistentIdentifier) -> Void

    var body: some View {
        if let task = run.opens {
            Button { open(task) } label: { content(opens: true).contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .help("Open the task")
        } else {
            content(opens: false)
        }
    }

    private func content(opens: Bool) -> some View {
        let look = RoutineRunLook(run.state)
        return HStack(spacing: 12) {
            Image(systemName: look.symbolName)
                .font(Stanford.ui(14, weight: .medium))
                .foregroundStyle(look.color)
                .frame(width: 20)
                .accessibilityLabel(look.title)
            Text(date)
                .font(Stanford.ui(14))
                .monospacedDigit()
                .foregroundStyle(Stanford.textSecondary)
                .lineLimit(2)
                .frame(width: Stanford.scaled(124), alignment: .leading)
            Text(sentence)
                .font(Stanford.ui(15))
                .foregroundStyle(Stanford.black)
                .lineLimit(2)
                .help(run.answer)
            Spacer(minLength: 12)
            if opens { CapabilityChevron() }
        }
        .padding(.vertical, 4)
        .frame(minHeight: 46)
        .accessibilityElement(children: .combine)
    }
}
