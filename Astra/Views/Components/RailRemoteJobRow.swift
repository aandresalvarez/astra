// One SSH job a task started, expanding in place to its last check, message,
// command and output.

import SwiftUI
import SwiftData
import ASTRACore
import ASTRAModels
import WorkspaceToolSupport

private typealias RailLayout = WorkspaceRailSectionPresentation.Layout

struct RailRemoteJobRow: View {
    let row: WorkspaceRailSectionPresentation.Row
    let task: AgentTask
    let job: RemoteWorkspaceJobRecord
    /// Another task's request waits on this task's jobs: they stay checked.
    let awaited: Bool

    @Environment(\.modelContext) private var modelContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var monitor = RemoteWorkspaceJobMonitor.shared
    @State private var isExpanded = false
    @State private var output = RemoteWorkspaceJobOutputState()

    var body: some View {
        VStack(alignment: .leading, spacing: isExpanded ? 6 : 0) {
            Button {
                withAnimation(AstraMotion.disclosure(reduceMotion: reduceMotion)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    CapabilityLeadingIcon(systemImage: row.systemImage, brand: nil, pointSize: RailLayout.leadingIconFontSize)
                        .foregroundStyle(Stanford.textSecondary)
                        .frame(width: TaskDetailsLayout.iconWidth)
                    // Labels share prefixes ("… attempt 2"): keep both ends.
                    Text(row.title)
                        .font(Stanford.ui(RailLayout.rowTitleFontSize))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    if let status = row.value {
                        Text(status)
                            .font(Stanford.caption(RailLayout.rowValueFontSize))
                            .foregroundStyle(Stanford.textSecondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(Stanford.ui(9, weight: .semibold))
                        .foregroundStyle(Stanford.textTertiary)
                        .frame(width: 10)
                }
                .frame(maxWidth: .infinity, minHeight: RailLayout.rowHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(row.title)
            .accessibilityValue(row.value ?? "")

            if isExpanded {
                details
                    .padding(.leading, TaskDetailsLayout.iconWidth + 8)
                    .padding(.bottom, 8)
            }
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 4) {
            Group {
                if let verified = job.lastVerifiedAt {
                    Text("Last checked \(verified.formatted(date: .omitted, time: .standard))")
                } else {
                    Text("Waiting for a complete SSH reply.")
                }
                if WorkspaceRailRemoteJobPresentation.isSettled(job, awaited: awaited) {
                    Text("ASTRA no longer checks this job by itself. Use Refresh to check it now.")
                }
                if let message = job.message { Text(message) }
                if let error = job.lastObservation?.error { Text(error) }
                Text("ASTRA keeps the workspace reserved: SSH job results cannot confirm that detached or external tools have stopped.")
                    .foregroundStyle(Stanford.textTertiary)
            }
            .font(Stanford.caption(RailLayout.rowValueFontSize))
            .foregroundStyle(Stanford.textSecondary)
            .fixedSize(horizontal: false, vertical: true)

            Text(job.command)
                .font(Stanford.mono(RailLayout.rowValueFontSize - 0.5))
                .foregroundStyle(Stanford.textTertiary)
                .lineLimit(3)
                .textSelection(.enabled)

            HStack(spacing: 8) {
                Button("Read output", action: readOutput)
                    .formButton()
                    .accessibilityLabel("Read output for \(row.title)")
                    .accessibilityIdentifier("RemoteJobOutput_\(job.jobID)")
                if WorkspaceRailRemoteJobPresentation.canCancel(job) {
                    Button("Cancel job") { monitor.requestCancellation(task: task, jobID: job.jobID, context: modelContext) }
                        .formButton()
                        .accessibilityLabel("Cancel \(row.title)")
                        .accessibilityIdentifier("RemoteJobCancel_\(job.jobID)")
                }
            }
            .controlSize(.small)
            .padding(.top, 2)

            if let selection = output.visible(for: task.id) {
                ScrollView {
                    Text(selection.text.map { $0.isEmpty ? "No output yet." : $0 } ?? "Loading output…")
                        .font(Stanford.mono(RailLayout.rowValueFontSize - 0.5))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 140)
            }
        }
    }

    private func readOutput() {
        let requestID = output.begin(taskID: task.id, jobID: job.jobID, label: row.title)
        Task {
            let text = await monitor.tail(task: task, jobID: job.jobID, context: modelContext)
            output.complete(requestID: requestID, text: text)
        }
    }
}
