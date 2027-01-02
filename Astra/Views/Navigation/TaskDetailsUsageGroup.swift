import SwiftData
import SwiftUI
import ASTRAModels

/// What the task has used so far.
struct TaskDetailsUsageGroup: View {
    let task: AgentTask
    let model: TaskDetailsModel

    @Environment(\.isWorkspaceArchived) private var isArchived

    var body: some View {
        if task.isLive {
            let usage = TaskDetailsUsage(
                tokens: task.tokensUsed, tokenBudget: task.tokenBudget, costUSD: task.costUSD,
                lastRun: model.outputs.files(of: task)?.lastRun
            )
            // An archived workspace has no next message, and a draft no page
            // that could show it.
            let rows = usage.rows(offersPreview: !isArchived && task.status != .draft)
            if !rows.isEmpty {
                TaskDetailsGroup(title: "Usage") {
                    ForEach(rows) { row($0) }
                }
            }
        }
    }

    @ViewBuilder
    private func row(_ row: TaskDetailsUsage.Row) -> some View {
        if row.opensPreview {
            Button { model.showContextPreview(of: task) } label: { label(row) }
                .buttonStyle(TaskDetailsRowButtonStyle())
                .help(row.help)
        } else {
            label(row)
                .help(row.help)
                .accessibilityElement(children: .combine)
        }
    }

    private func label(_ row: TaskDetailsUsage.Row) -> some View {
        TaskDetailsRow(
            symbolName: row.symbolName, title: row.title, value: row.value, accessory: row.opensPreview ? .goes : nil
        )
    }
}

extension TaskDetailsUsage.LastRun {
    /// The run that started last. Its own question to the store: the task has
    /// no list of its runs that could be read without loading every one.
    nonisolated static func read(of owner: PersistentIdentifier, in context: ModelContext) throws -> Self? {
        var query = FetchDescriptor<TaskRun>(
            predicate: TaskOwnerPredicate.pick(
                for: owner, in: context,
                indexed: TaskOwnerPredicate.runs(ownedBy: owner),
                portable: #Predicate<TaskRun> { $0.task?.persistentModelID == owner }
            ),
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
        )
        query.fetchLimit = 1
        query.propertiesToFetch = [\.startedAt, \.completedAt, \.inputTokens]
        return try context.fetch(query).first.map {
            Self(startedAt: $0.startedAt, completedAt: $0.completedAt, inputTokens: $0.inputTokens)
        }
    }
}
