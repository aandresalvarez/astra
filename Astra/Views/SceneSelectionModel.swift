import Foundation
import SwiftUI
import ASTRAModels

enum SceneSelectionSurface: Equatable {
    case none
    case workspace(UUID)
    case task(UUID)
    case workspaceApp(UUID)
    case taskComposer(UUID?)
    case appComposer(UUID?)
    case globalPage(WorkspaceGlobalPage)
}

/// A page that belongs to no workspace. Only workspace navigation has them.
enum WorkspaceGlobalPage: Hashable, Sendable {
    /// The tasks of every workspace.
    case allTasks
    /// What ASTRA can use, and the accounts and keys for it.
    case allCapabilities

    /// For the measurements of a change of screen.
    var screenName: String {
        switch self {
        case .allTasks: "all_tasks"
        case .allCapabilities: "all_capabilities"
        }
    }
}

struct SceneSelectionApplyResult: Equatable {
    let clearedWorkspaceAppSurface: Bool
    let cancelledWorkspaceAppComposer: Bool
}

/// The single mutable owner for ContentView's scene selection tuple.
///
/// Pure route restoration stays in `ContentSceneState`; this model owns the
/// stateful invariant that task, workspace app, task composer, and app composer
/// surfaces are mutually exclusive while the selected workspace is retained as
/// the durable context those surfaces sit inside.
@MainActor
final class SceneSelectionModel: ObservableObject {
    @Published private var heldTask: AgentTask?
    private(set) var selectedTask: AgentTask? {
        get { heldTask?.isLive == true ? heldTask : nil }
        set { heldTask = newValue }
    }
    /// An imported draft still owns its browser session while being replaced.
    /// A retired selection is not a new-task composer.
    var usesSharedComposerBrowser: Bool { heldTask == nil || isComposingTask }
    @Published private(set) var selectedWorkspace: Workspace?
    @Published private(set) var selectedWorkspaceApp: WorkspaceApp?
    @Published private(set) var isComposingWorkspaceApp = false
    @Published private(set) var isComposingTask = false
    /// Explicit configuration must remain reachable even without any tasks.
    @Published private(set) var isShowingWorkspaceConfiguration = false
    /// The page of the selected workspace, while no task is open. Every intent
    /// below sets it as part of its own transition; only the workspace
    /// navigation preview shows it.
    @Published private(set) var workspaceSection: WorkspaceSection = .overview {
        didSet { if workspaceSection != oldValue { sectionStartsWithCursor = false } }
    }
    /// True when the page was opened to write in it, by a button that says so.
    /// It ends with the visit: the next one must not take the keyboard.
    @Published private(set) var sectionStartsWithCursor = false
    /// Goes up each time a person asks for a page, also for the one they are on:
    /// a page that shows a conversation goes back to its own content.
    @Published private(set) var sectionRequest = 0
    /// The page over all workspaces, while one is open. It takes the place of
    /// everything else in the detail pane, and every intent that shows
    /// something there ends it. `selectedWorkspace` stays: it is where the
    /// person was.
    @Published private(set) var globalPage: WorkspaceGlobalPage?
    /// `selectedWorkspace?.id` while a page over all workspaces is open. The id
    /// cannot be read from a workspace that was deleted.
    private var workspaceIDBehindGlobalPage: UUID?
    /// Goes up when an intent wants the cursor in the new-task composer.
    @Published private(set) var composerFocusRequest = 0
    /// Whether the window shows workspace sections. They hold the new-task
    /// composer, which is otherwise a screen of its own.
    @Published var usesWorkspaceSections = false {
        didSet { if !usesWorkspaceSections { leaveGlobalPage() } }
    }
    private var didOpenLaunchComposer = false
    private var keepsComposerThroughWorkspaceFlow = false

    var activeSurface: SceneSelectionSurface {
        if let selectedTask {
            return .task(selectedTask.id)
        }
        if let globalPage {
            return .globalPage(globalPage)
        }
        if isComposingWorkspaceApp {
            return .appComposer(selectedWorkspace?.id)
        }
        if isComposingTask {
            return .taskComposer(selectedWorkspace?.id)
        }
        if let selectedWorkspaceApp {
            return .workspaceApp(selectedWorkspaceApp.id)
        }
        if let selectedWorkspace {
            return .workspace(selectedWorkspace.id)
        }
        return .none
    }

    /// The workspace a new task would start in, while the detail pane shows the
    /// new-task composer: the explicit one, or the one a workspace with no tasks
    /// shows on its own. `isComposingTask` alone misses the second.
    var newTaskComposerWorkspaceID: UUID? {
        guard globalPage == nil else { return nil }
        let workspace = selectedTask?.workspace ?? selectedWorkspace
        let presentation = ContentDetailPresentation.resolve(
            selectedTask: selectedTask,
            effectiveWorkspace: workspace,
            isComposingTask: isComposingTask,
            selectedWorkspaceApp: selectedWorkspaceApp,
            isComposingWorkspaceApp: isComposingWorkspaceApp,
            isShowingWorkspaceConfiguration: isShowingWorkspaceConfiguration,
            usesWorkspaceSections: usesWorkspaceSections
        )
        if usesWorkspaceSections {
            return presentation == .workspaceHome && workspaceSection.hasComposer ? workspace?.id : nil
        }
        return presentation == .newTaskComposer ? workspace?.id : nil
    }

    var shouldClearWorkspaceAppSurfaceAfterWorkspaceChange: Bool {
        if isComposingWorkspaceApp { return false }
        guard let selectedWorkspaceApp else { return false }
        return selectedWorkspaceApp.workspaceID != selectedWorkspace?.id
    }

    func restoreWorkspace(_ workspace: Workspace?) {
        selectedTask = nil
        selectedWorkspace = workspace
        clearTransientSurfaces()
    }

    func openWorkspace(_ workspace: Workspace?) {
        selectedTask = nil
        selectedWorkspace = workspace
        workspaceSection = .overview
        // A click on a workspace means "work here": its page comes back to its
        // own content, with the cursor in the composer.
        sectionRequest += 1
        composerFocusRequest += 1
        clearTransientSurfaces()
    }

    /// Shows a page of a workspace: the selected one, or `workspace`. It leaves
    /// an open task, app or app composer.
    func openSection(
        _ section: WorkspaceSection, in workspace: Workspace? = nil, startsWithCursor: Bool = false
    ) {
        let target = workspace ?? selectedTask?.workspace ?? selectedWorkspace
        selectedTask = nil
        selectedWorkspace = target
        workspaceSection = section
        sectionStartsWithCursor = startsWithCursor
        sectionRequest += 1
        clearTransientSurfaces()
    }

    func openWorkspaceConfiguration(_ workspace: Workspace) {
        openWorkspace(workspace)
        // With sections, the pages of the workspace are its configuration.
        isShowingWorkspaceConfiguration = !usesWorkspaceSections
    }

    /// Shows the tasks of every workspace, in place of the open task, app or
    /// composer. The selected workspace and its page stay for the way back.
    func openAllTasks() { openGlobalPage(.allTasks) }

    /// Shows what ASTRA can use, in the same way.
    func openAllCapabilities() { openGlobalPage(.allCapabilities) }

    private func openGlobalPage(_ page: WorkspaceGlobalPage) {
        guard usesWorkspaceSections else { return }
        selectedTask = nil
        clearTransientSurfaces()
        globalPage = page
        workspaceIDBehindGlobalPage = selectedWorkspace?.isLive == true ? selectedWorkspace?.id : nil
    }

    /// The workspace the person was in left the list while a page over all of
    /// them is open. That page stays, and the way back is another workspace.
    func replaceWorkspaceBehindGlobalPage(with workspace: Workspace) {
        guard globalPage != nil else { return }
        selectedWorkspace = workspace
        workspaceSection = .overview
        workspaceIDBehindGlobalPage = workspace.id
    }

    /// With nil it only lets go of the open task. That shows nothing by itself,
    /// so a page over all workspaces stays.
    func openTask(_ task: AgentTask?) {
        isShowingWorkspaceConfiguration = false
        guard let task, task.isLive else {
            selectedTask = nil
            isComposingTask = false
            return
        }
        leaveGlobalPage()
        if let taskWorkspace = task.workspace {
            selectedWorkspace = taskWorkspace
        }
        selectedTask = task
        workspaceSection = .tasks
        selectedWorkspaceApp = nil
        isComposingTask = false
        isComposingWorkspaceApp = false
    }

    func openApp(_ app: WorkspaceApp?, workspace: Workspace? = nil) {
        leaveGlobalPage()
        isShowingWorkspaceConfiguration = false
        if let workspace {
            selectedWorkspace = workspace
        }
        selectedTask = nil
        selectedWorkspaceApp = app
        workspaceSection = .apps
        isComposingTask = false
        isComposingWorkspaceApp = false
    }

    func composeTask(workspace: Workspace? = nil) {
        leaveGlobalPage()
        isShowingWorkspaceConfiguration = false
        if let workspace {
            selectedWorkspace = workspace
        }
        selectedTask = nil
        selectedWorkspaceApp = nil
        if !workspaceSection.hasComposer { workspaceSection = .tasks }
        composerFocusRequest += 1
        isComposingTask = true
        isComposingWorkspaceApp = false
    }

    /// Launch landing: opens the new-task composer in the restored workspace
    /// instead of that workspace's home or last task. A no-op without a
    /// workspace or over a workspace app surface, and runs once per scene since
    /// the view's appear handler can fire again.
    func openLaunchComposerOnce() {
        guard !didOpenLaunchComposer, let selectedWorkspace,
              selectedWorkspaceApp == nil,
              !isComposingWorkspaceApp else { return }
        didOpenLaunchComposer = true
        composeTask(workspace: selectedWorkspace)
    }

    /// Moves the new-task composer to another workspace without leaving it. A
    /// workspace with no tasks shows the composer without `isComposingTask`
    /// being set, so this also establishes composition rather than requiring it.
    func retargetComposer(to workspace: Workspace) {
        guard selectedTask == nil, selectedWorkspace?.id != workspace.id else { return }
        composeTask(workspace: workspace)
    }

    /// Marks that the workspace create or import the composer's switcher started
    /// will select a workspace: `apply` then keeps the composer (and its draft)
    /// open on it instead of leaving for that workspace's home. The flow ends
    /// when that selection lands, or when the sheet or panel closes without one.
    func beginComposerWorkspaceFlow() {
        keepsComposerThroughWorkspaceFlow = true
    }

    var isInComposerWorkspaceFlow: Bool { keepsComposerThroughWorkspaceFlow }

    /// Re-arms or ends the flow after a step of it has run. A mixed import
    /// selects its legacy half at once, which consumes the marker, while its
    /// package reviews are still to come, so the caller sets it back to whether
    /// reviews remain.
    func setComposerWorkspaceFlow(_ isActive: Bool) {
        keepsComposerThroughWorkspaceFlow = isActive
    }

    func endComposerWorkspaceFlow() {
        keepsComposerThroughWorkspaceFlow = false
    }

    func composeApp(workspace: Workspace? = nil) {
        leaveGlobalPage()
        isShowingWorkspaceConfiguration = false
        if let workspace {
            selectedWorkspace = workspace
        }
        selectedTask = nil
        selectedWorkspaceApp = nil
        workspaceSection = .apps
        isComposingTask = false
        isComposingWorkspaceApp = true
    }

    func clear() {
        selectedTask = nil
        clearTransientSurfaces()
    }

    func clearWorkspaceAppSurface() {
        selectedWorkspaceApp = nil
        isComposingWorkspaceApp = false
    }

    @discardableResult
    func apply(_ update: ContentWorkspaceSelectionUpdate) -> SceneSelectionApplyResult {
        let previousSelectedWorkspaceApp = selectedWorkspaceApp
        let wasComposingWorkspaceApp = isComposingWorkspaceApp
        let preserveWorkspaceAppSurface = shouldPreserveWorkspaceAppSurface(for: update)
        // By identity, not id: a Replace import re-creates the selected workspace
        // under the same id as a new model object, and that is still a change.
        let keepsComposer = keepsComposerThroughWorkspaceFlow
            && update.selectedTask == nil
            && update.selectedWorkspace != nil
            && update.selectedWorkspace !== selectedWorkspace

        // Selecting a different workspace is not a compose intent, so it leaves
        // the composer; `composeTask(workspace:)` and a composer-started workspace
        // flow are the intents that stay. Decided here, as part of the
        // transition, so no observer has to infer it from the change afterwards.
        let changesWorkspace = update.selectedWorkspace !== selectedWorkspace
        // A link or a notification asks for the workspace, also for the one that
        // is open. The other updates only follow a change in the list.
        let opensWorkspace = update.workspaceAppSurfacePolicy == .clear && update.selectedTask == nil

        if changesWorkspace || update.selectedTask != nil || update.isComposingTask {
            isShowingWorkspaceConfiguration = false
        }
        // A workspace that was deleted takes the selection with it. That is not
        // a wish to see the next one, so the page over all of them stays. A new
        // or imported workspace is, also an import that replaces the selected
        // one: that comes back with the same id.
        let losesWorkspace = update.selectedWorkspace == nil
            || (selectedWorkspace?.isLive == false && update.selectedWorkspace?.id != workspaceIDBehindGlobalPage)
        if opensWorkspace || update.selectedTask != nil || (changesWorkspace && !losesWorkspace) {
            leaveGlobalPage()
        }
        // A new or imported workspace arrives with the task that was open in the
        // old one. The window lets go of it next, so it does not choose the page.
        let leavesTask = changesWorkspace && update.selectedTask.map {
            !$0.isLive || $0.workspace?.id != update.selectedWorkspace?.id
        } ?? false
        selectedWorkspace = update.selectedWorkspace
        if globalPage != nil { workspaceIDBehindGlobalPage = update.selectedWorkspace?.id }
        selectedTask = update.selectedTask
        if update.selectedTask != nil, !leavesTask {
            workspaceSection = .tasks
        } else if changesWorkspace || opensWorkspace {
            workspaceSection = .overview
        }
        if opensWorkspace {
            sectionRequest += 1
            composerFocusRequest += 1
        }
        isComposingTask = (update.isComposingTask && !changesWorkspace) || keepsComposer
        if keepsComposer {
            keepsComposerThroughWorkspaceFlow = false
        }
        if !preserveWorkspaceAppSurface {
            selectedWorkspaceApp = nil
            isComposingWorkspaceApp = false
        }

        return SceneSelectionApplyResult(
            clearedWorkspaceAppSurface: (previousSelectedWorkspaceApp != nil || wasComposingWorkspaceApp)
                && selectedWorkspaceApp == nil
                && !isComposingWorkspaceApp,
            cancelledWorkspaceAppComposer: wasComposingWorkspaceApp && !isComposingWorkspaceApp
        )
    }

    private func leaveGlobalPage() {
        if globalPage != nil { globalPage = nil }
    }

    private func clearTransientSurfaces() {
        leaveGlobalPage()
        isShowingWorkspaceConfiguration = false
        selectedWorkspaceApp = nil
        isComposingTask = false
        isComposingWorkspaceApp = false
    }

    private func shouldPreserveWorkspaceAppSurface(for update: ContentWorkspaceSelectionUpdate) -> Bool {
        guard update.workspaceAppSurfacePolicy == .preserveIfWorkspaceMatches,
              update.selectedTask == nil,
              let workspaceID = update.selectedWorkspace?.id else {
            return false
        }
        if isComposingWorkspaceApp {
            return selectedWorkspace?.id == workspaceID
        }
        if let selectedWorkspaceApp {
            return selectedWorkspaceApp.workspaceID == workspaceID
        }
        return false
    }
}
