import SwiftData
import SwiftUI
import ASTRAModels

/// What a task does with one page of the shelf. A private page has none.
struct WorkspacePageUse: Equatable {
    let state: TaskPageState
    /// The task that is open has the page.
    let isOwn: Bool
    /// The name of the task that has it.
    var taskTitle = ""
    /// Its run is on, and goes on when the page closes.
    var isRunning = true

    /// ASTRA asks before a page closes that a task works in or waits at.
    var isInUse: Bool { state != .idle }

    /// For the question before it closes: the open task needs no name.
    var otherTask: String? { isOwn ? nil : taskTitle }

    /// What VoiceOver says after the name of the tab, where others see the sign.
    var tabValue: String {
        switch (state, isOwn) {
        case (.idle, true): "This task can use it"
        case (.working, true): "This task is using it"
        case (.paused, true): "You have control"
        case (.signIn, true): "It needs you to sign in"
        case (.idle, false): "Another task can use it"
        case (.working, false): "Another task is using it"
        case (.paused, false): "You have control, and another task waits"
        case (.signIn, false): "Another task needs you to sign in here"
        }
    }
}

@MainActor
extension WorkspacePageUse {
    /// Reading it in a view body follows the page: `TaskPages` is observed, and
    /// of the task only its status and its title.
    init?(
        of page: ShelfBrowserSession, openTask: ShelfBrowserOwner?, in context: ModelContext,
        taskPages: TaskPages? = nil
    ) {
        let taskPages = taskPages ?? .shared
        guard let owner = taskPages.owner(of: page) else { return nil }
        let task = Self.task(owner, in: context)
        self.init(
            state: taskPages.state(of: page, isRunning: task?.status == .running),
            isOwn: owner == openTask,
            taskTitle: task?.title ?? "Another task",
            isRunning: task?.status == .running
        )
    }

    /// The row of the task, while it is there. A task that has a page is
    /// normally in the context already.
    static func task(_ owner: ShelfBrowserOwner, in context: ModelContext) -> AgentTask? {
        guard let id = owner.modelID else { return nil }
        if let task: AgentTask = context.registeredModel(for: id) { return task.isLive ? task : nil }
        var descriptor = FetchDescriptor<AgentTask>(predicate: #Predicate { $0.persistentModelID == id })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }
}
