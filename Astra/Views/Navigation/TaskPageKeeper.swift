import SwiftData
import SwiftUI
import ASTRAModels

/// Makes the page of a task private again when the task is closed or deleted,
/// wherever that happens, and lets the task go on when the person gave its page
/// back after the run had to stop.
///
/// Put one in each window. It draws nothing, and while no task has a page it
/// looks at nothing.
struct TaskPageKeeper: View {
    let taskQueue: TaskQueue

    var body: some View {
        ZStack {
            ForEach(TaskPages.shared.owners, id: \.self) { TaskPageOwnerWatch(owner: $0, taskQueue: taskQueue) }
        }
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }
}

/// Follows one task that has a page.
private struct TaskPageOwnerWatch: View {
    let owner: ShelfBrowserOwner
    let taskQueue: TaskQueue

    @Environment(\.modelContext) private var modelContext
    @State private var task: AgentTask?

    /// The page can be given back while the run that has to stop still writes
    /// its last words, so both count: that a message is due, and the task.
    private struct Due: Equatable {
        let wait: TaskPageWait?
        let status: TaskStatus?
    }

    var body: some View {
        Color.clear
            .onAppear(perform: find)
            .onChange(of: task.map(TaskPageOwnership.isOver)) { _, isOver in
                if isOver == true { TaskPages.shared.forget(owner) }
            }
            .onChange(of: task?.isLive == true && task?.status == .cancelled) { _, isStopped in
                if isStopped { TaskPages.shared.taskStopped(owner) }
            }
            .onChange(of: due, initial: true) { sendDueMessage() }
            // A deleted task tells nobody. Its row is gone after a save. The end
            // of a run is not complete with its status either.
            .onReceive(
                NotificationCenter.default.publisher(for: ModelContext.didSave).receive(on: DispatchQueue.main)
            ) { _ in storeChanged() }
            .background { SonomaSaveSignal<TaskTurnRequest> { storeChanged() } }
    }

    private func storeChanged() {
        if let task, TaskPageOwnership.isOver(task) { TaskPages.shared.forget(owner) }
        sendDueMessage()
    }

    private var due: Due {
        let wait = TaskPages.shared.owedMessage(to: owner)
        return Due(wait: wait, status: wait == nil || task?.isLive != true ? nil : task?.status)
    }

    /// The keeper of another window finds no message any more.
    private func sendDueMessage() {
        guard let wait = TaskPages.shared.owedMessage(to: owner), let task,
              TaskPageFollowUp.send(after: wait, to: task, taskQueue: taskQueue, modelContext: modelContext)
        else { return }
        _ = TaskPages.shared.takeOwedMessage(of: owner)
    }

    private func find() {
        do {
            let found = try TaskPageOwnership.task(of: owner, in: modelContext)
            task = found
            if found.map(TaskPageOwnership.isOver) ?? true { TaskPages.shared.forget(owner) }
        } catch {
            // Not a reason to take the page away. The next time finds it.
            AppLogger.audit(.taskFailed, category: "UI", taskID: owner.taskID, fields: [
                "operation": "find_task_of_page",
                "error_type": String(describing: type(of: error))
            ], level: .warning)
        }
    }
}

/// How long a task keeps its page.
@MainActor
enum TaskPageOwnership {
    static func isOver(_ task: AgentTask) -> Bool { !task.isLive || task.isDone }

    /// Whether the page of the composer can go to this new task now. A task that
    /// could not be saved has a temporary identity, and nobody would find its
    /// page later. A draft with an approved plan can still be replaced by another
    /// task. A task that starts after another one is a draft until then, and
    /// nobody asks about it again.
    static func takesPageOfComposer(_ task: AgentTask) -> Bool {
        task.persistentModelID.storeIdentifier != nil && (task.status != .draft || task.chainedFromID != nil)
    }

    /// Nil when there is no such task any more. Imported copies share the
    /// portable ID, so the model decides which one it is. A page that was given
    /// before the first save of the task has a model ID that no row has.
    static func task(of owner: ShelfBrowserOwner, in context: ModelContext) throws -> AgentTask? {
        let taskID = owner.taskID
        let copies = try context.fetch(FetchDescriptor<AgentTask>(predicate: #Predicate { $0.id == taskID }))
            .filter(\.isLive)
        if let exact = copies.first(where: { $0.persistentModelID == owner.modelID }) { return exact }
        let isUnsaved = owner.modelID?.storeIdentifier == nil
        return isUnsaved && copies.count == 1 ? copies.first : nil
    }
}
