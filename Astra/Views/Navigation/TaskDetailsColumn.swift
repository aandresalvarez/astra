import SwiftData
import SwiftUI
import ASTRAModels
import ASTRAPersistence

/// What the column asks the window to do.
@MainActor
struct TaskDetailsActions {
    /// Opens a file this task made or got. The path is absolute.
    var openOutput: (String) -> Void = { _ in }
    /// Opens a changed file of the checkout. The path is absolute, and the file
    /// was there when the person clicked.
    var openChangedFile: (String) -> Void = { _ in }
    /// Opens a routine.
    var openRoutine: (TaskSchedule) -> Void = { _ in }
    /// Goes to a task the column made, for example to answer the comments of a
    /// pull request.
    var showTaskCreated: (AgentTask) -> Void = { _ in }
    /// Starts a new routine from the open task. When nil, the column has no row
    /// for it.
    var repeatTask: (() -> Void)?
    /// Opens a remote server to change it. When nil, a server is only a fact.
    var editServer: ((SSHConnection) -> Void)?
}

/// What the open task changed, made and used, and where it runs: a column beside
/// the conversation, with its own line at the left edge.
///
/// It stays while the person goes from task to task, so everything it loads is
/// kept with the task or the checkout it is about, and is shown only for that.
struct TaskDetailsColumn: View {
    static let width: CGFloat = 264

    let task: AgentTask
    /// Nil for a task that belongs to none: it still has files and numbers.
    let workspace: Workspace?
    let sshReloadTrigger: Int
    /// Owned by the window: a pull request draft that is being written, or an
    /// image that downloads, is still here when the person comes back from
    /// another page.
    let model: TaskDetailsModel
    let actions: TaskDetailsActions

    @State private var relay = TaskDetailsRelay()

    var body: some View {
        // The window builds this for each piece of a streamed answer, with new
        // closures. Only the relay takes them; the content is compared.
        let _ = relay.update(actions)
        HStack(spacing: 0) {
            Divider()
            // Asked here too: the compared content is not built again when only
            // the task under it is deleted.
            if task.isLive, workspace?.isLive != false {
                TaskDetailsContent(
                    task: task, workspace: workspace, sshReloadTrigger: sshReloadTrigger,
                    model: model, relay: relay
                )
                .equatable()
            } else {
                Color.clear
            }
        }
        .frame(width: Self.width)
        .background(Stanford.workspaceContent)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Task details")
    }
}

/// The newest closures of the window, for a part that is not built again when
/// only a closure changes.
@MainActor
final class TaskDetailsRelay {
    private(set) var actions = TaskDetailsActions()

    func update(_ actions: TaskDetailsActions) { self.actions = actions }
}

/// The groups, in the order of the column. A group without facts has no view.
enum TaskDetailsGroupKind: CaseIterable {
    case changes
    case outputs
    case attached
    case remoteJobs
    case runsIn
    case routine
    case usage
}

struct TaskDetailsContent: View, Equatable {
    let task: AgentTask
    let workspace: Workspace?
    let sshReloadTrigger: Int
    let model: TaskDetailsModel
    let relay: TaskDetailsRelay

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.task === rhs.task && lhs.workspace === rhs.workspace
            && lhs.sshReloadTrigger == rhs.sshReloadTrigger
            && lhs.model === rhs.model && lhs.relay === rhs.relay
    }

    var body: some View {
        // A deleted model can be drawn once more, and its arrays then trap.
        if task.isLive, workspace?.isLive != false {
            ScrollView {
                VStack(alignment: .leading, spacing: TaskDetailsLayout.groupSpacing) {
                    ForEach(TaskDetailsGroupKind.allCases, id: \.self, content: group)
                }
                .padding(TaskDetailsLayout.padding)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // What the person opened in a group belongs to that task.
            .id(task.persistentModelID)
            .modifier(TaskDetailsLifecycle(
                task: task, workspace: workspace, sshReloadTrigger: sshReloadTrigger, model: model
            ))
        } else {
            Color.clear
        }
    }

    /// The column asks for a group again by itself.
    @ViewBuilder
    private func group(_ kind: TaskDetailsGroupKind) -> some View {
        if task.isLive, workspace?.isLive != false { liveGroup(kind) }
    }

    @ViewBuilder
    private func liveGroup(_ kind: TaskDetailsGroupKind) -> some View {
        switch kind {
        case .changes:
            if let workspace, let git = model.git(for: task, in: workspace) {
                TaskDetailsChangesGroup(
                    git: git, unavailable: model.worktreeProblem(of: task),
                    canChooseCheckout: model.canChooseCheckout(for: task), relay: relay
                )
            }
        case .outputs:
            TaskDetailsOutputsGroup(task: task, loader: model.outputs, relay: relay)
        case .attached:
            TaskDetailsAttachedGroup(task: task, loader: model.outputs, relay: relay)
        case .remoteJobs:
            TaskDetailsRemoteJobsGroup(task: task)
        case .runsIn:
            if let workspace { TaskDetailsRunsInGroup(task: task, workspace: workspace, model: model, relay: relay) }
        case .routine:
            if let workspace { TaskDetailsRoutineGroup(task: task, workspace: workspace, relay: relay) }
        case .usage:
            TaskDetailsUsageGroup(task: task, model: model)
        }
    }
}

/// When the column looks again.
private struct TaskDetailsLifecycle: ViewModifier {
    private typealias Rail = WorkspaceRailEnvironmentLifecycle

    let task: AgentTask
    let workspace: Workspace?
    let sshReloadTrigger: Int
    let model: TaskDetailsModel

    @Environment(\.scenePhase) private var scenePhase
    @State private var returnsToApp = 0

    private struct ServersKey: Equatable {
        let workspacePath: String
        let reloadTrigger: Int
    }

    func body(content: Content) -> some View {
        if !task.isLive || workspace?.isLive == false {
            content
        } else if let workspace {
            watchingTask(watching(workspace, content))
        } else {
            watchingTask(content)
        }
    }

    private func watching(_ workspace: Workspace, _ content: Content) -> some View {
        content
            .task(id: Rail.RepositoryContext(workspace: workspace, task: task)) {
                guard await deferViewUpdate() else { return }
                await model.loadChanges(of: task, in: workspace, isActive: scenePhase == .active)
                await model.watchWorktree(of: task)
            }
            .task(id: Rail.ContainerContext(workspace: workspace, task: task)) {
                guard await deferViewUpdate() else { return }
                await model.loadContainers(of: task, in: workspace)
            }
            .task(id: ServersKey(workspacePath: workspace.primaryPath, reloadTrigger: sshReloadTrigger)) {
                await model.loadServers(workspacePath: workspace.primaryPath)
            }
            .task(id: returnsToApp) {
                guard returnsToApp > 0 else { return }
                // Docker or its image may have come or gone outside ASTRA.
                await model.loadContainers(of: task, in: workspace, looksAgain: true)
            }
    }

    private func watchingTask(_ content: some View) -> some View {
        content
            .background { TaskDetailsOutputsTrigger(task: task, loader: model.outputs).id(task.persistentModelID) }
            .onAppear { model.columnAppeared() }
            .onDisappear { model.columnDisappeared() }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return model.pause() }
                model.resume()
                returnsToApp += 1
            }
    }

    /// The models publish, which a view update does not allow.
    private func deferViewUpdate() async -> Bool {
        do { try await Task.sleep(for: .milliseconds(1)) } catch { return false }
        return !Task.isCancelled && task.isLive && workspace?.isLive != false
    }
}
