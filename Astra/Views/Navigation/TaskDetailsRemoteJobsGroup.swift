import SwiftData
import SwiftUI
import ASTRAModels
import WorkspaceToolSupport

/// The SSH jobs the open task started. Its own view, because any job of the
/// app that changes makes it look again.
struct TaskDetailsRemoteJobsGroup: View {
    let task: AgentTask

    @Environment(\.modelContext) private var modelContext
    @State private var monitor = RemoteWorkspaceJobMonitor.shared

    var body: some View {
        if task.isLive {
            let jobs = monitor.presentation(task: task, context: modelContext)
            TaskDetailsRemoteJobList(
                task: task, jobs: jobs.jobs, checkError: jobs.error,
                isChecking: jobs.refreshing, awaited: jobs.awaited
            ) {
                Task { await monitor.refresh(task: task, context: modelContext, force: true) }
            }
        }
    }
}

struct TaskDetailsRemoteJobList: View {
    let task: AgentTask
    let jobs: [RemoteWorkspaceJobRecord]
    let checkError: String?
    let isChecking: Bool
    let awaited: Bool
    let refresh: () -> Void

    @State private var showsAll = false

    /// The jobs in the order of the journal. A job that can still change is
    /// never behind "Show all": it is the reason to look here.
    static func visible(
        _ rows: [WorkspaceRailSectionPresentation.RemoteJob], showsAll: Bool
    ) -> [WorkspaceRailSectionPresentation.RemoteJob] {
        let limit = TaskDetailsShortList.remoteJobLimit
        let count = TaskDetailsShortList.visibleCount(of: rows.count, limit: limit, showsAll: showsAll)
        guard count < rows.count else { return rows }
        let open = rows.filter { !$0.isSettled }.map(\.id)
        let newest = rows.filter(\.isSettled).suffix(max(0, limit - open.count)).map(\.id)
        let shown = Set(open + newest)
        return rows.filter { shown.contains($0.id) }
    }

    var body: some View {
        let facts = WorkspaceRailRemoteJobPresentation.facts(jobs: jobs, checkError: checkError, awaited: awaited)
        let visible = Self.visible(facts.jobs, showsAll: showsAll)
        let rows = WorkspaceRailSectionPresentation.remoteJobsBox(.init(jobs: visible, checkFailed: facts.checkFailed))?.rows ?? []
        if !rows.isEmpty {
            TaskDetailsGroup(title: "Remote jobs", accessory: { refreshButton }) {
                ForEach(rows) { row in
                    if case .remoteJob(let id) = row.kind, let job = jobs.first(where: { $0.jobID == id }) {
                        RailRemoteJobRow(
                            row: row, task: task, job: job, awaited: awaited,
                            iconWidth: TaskDetailsLayout.iconWidth, inset: 0
                        )
                    } else {
                        TaskDetailsRow(symbolName: row.systemImage, title: row.title).help(checkError ?? "")
                    }
                }
                if visible.count < facts.jobs.count {
                    TaskDetailsShowAllButton(count: facts.jobs.count) { showsAll = true }
                }
                if let checkError {
                    TaskDetailsNote(text: checkError).padding(.leading, TaskDetailsLayout.textInset)
                }
            }
        }
    }

    @ViewBuilder
    private var refreshButton: some View {
        if isChecking {
            ProgressView().controlSize(.mini)
        } else {
            Button(action: refresh) {
                Image(systemName: "arrow.clockwise")
                    .font(Stanford.ui(11, weight: .semibold))
                    .foregroundStyle(Stanford.textTertiary)
                    .frame(width: 22, height: 22, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Refresh: check the remote jobs now")
            .accessibilityLabel("Refresh remote jobs")
        }
    }
}
