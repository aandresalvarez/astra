import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// The page over all workspaces is one more thing the detail pane can show, so
/// each intent either ends it or says why it does not.
@Suite("Scene selection of the All tasks page")
@MainActor
struct SceneSelectionGlobalPageTests {
    private func makeSelection() -> SceneSelectionModel {
        let model = SceneSelectionModel()
        model.usesWorkspaceSections = true
        return model
    }

    private func makeWorkspace(_ name: String = "Example reports") -> Workspace {
        Workspace(name: name, primaryPath: "/tmp/example/\(name)")
    }

    private func makeTask(in workspace: Workspace?) -> AgentTask {
        AgentTask(title: "Example task", goal: "example", workspace: workspace)
    }

    private func makeApp(in workspace: Workspace) -> WorkspaceApp {
        WorkspaceApp(
            workspaceID: workspace.id, logicalID: "example", name: "Example",
            manifestRelativePath: ".astra/apps/example/manifest.json",
            appDirectoryRelativePath: ".astra/apps/example", manifestDigest: "digest"
        )
    }

    private func coordinator(_ model: SceneSelectionModel) -> ContentWorkspaceSelectionCoordinator {
        ContentWorkspaceSelectionCoordinator(
            selectedTask: model.selectedTask, selectedWorkspace: model.selectedWorkspace,
            isComposingTask: model.isComposingTask
        )
    }

    @Test("It takes the place of a task, an app and a composer, and keeps the workspace")
    func openingIt() {
        let workspace = makeWorkspace()
        let task = makeTask(in: workspace)
        let app = makeApp(in: workspace)
        let before: [(SceneSelectionModel) -> Void] = [
            { $0.openWorkspace(workspace) },
            { $0.openSection(.routines, in: workspace) },
            { $0.openTask(task) },
            { $0.openApp(app, workspace: workspace) },
            { $0.composeTask(workspace: workspace) },
            { $0.composeApp(workspace: workspace) }
        ]
        for open in before {
            let model = makeSelection()
            open(model)
            let section = model.workspaceSection
            model.openAllTasks()
            #expect(model.globalPage == .allTasks)
            #expect(model.activeSurface == .globalPage(.allTasks))
            #expect(model.selectedWorkspace === workspace)
            #expect(model.workspaceSection == section)
            #expect(model.selectedTask == nil)
            #expect(model.selectedWorkspaceApp == nil)
            #expect(!model.isComposingTask && !model.isComposingWorkspaceApp)
            #expect(model.newTaskComposerWorkspaceID == nil)
        }
    }

    @Test("Every intent that shows something ends it")
    func intentsThatEndIt() {
        let workspace = makeWorkspace()
        let other = makeWorkspace("Example site")
        let task = makeTask(in: other)
        let loose = makeTask(in: nil)
        let app = makeApp(in: workspace)
        let intents: [(String, (SceneSelectionModel) -> Void, SceneSelectionSurface)] = [
            ("restore", { $0.restoreWorkspace(workspace) }, .workspace(workspace.id)),
            ("open the same workspace", { $0.openWorkspace(workspace) }, .workspace(workspace.id)),
            ("open another workspace", { $0.openWorkspace(other) }, .workspace(other.id)),
            ("open a section", { $0.openSection(.context) }, .workspace(workspace.id)),
            ("open a board", { $0.openSection(.tasks, in: other) }, .workspace(other.id)),
            ("configuration", { $0.openWorkspaceConfiguration(workspace) }, .workspace(workspace.id)),
            ("open a task", { $0.openTask(task) }, .task(task.id)),
            ("open a task without a workspace", { $0.openTask(loose) }, .task(loose.id)),
            ("open an app", { $0.openApp(app) }, .workspaceApp(app.id)),
            ("close an app", { $0.openApp(nil) }, .workspace(workspace.id)),
            ("compose a task", { $0.composeTask() }, .taskComposer(workspace.id)),
            ("compose a task elsewhere", { $0.composeTask(workspace: other) }, .taskComposer(other.id)),
            ("retarget the composer", { $0.retargetComposer(to: other) }, .taskComposer(other.id)),
            ("compose an app", { $0.composeApp() }, .appComposer(workspace.id)),
            ("launch composer", { $0.openLaunchComposerOnce() }, .taskComposer(workspace.id)),
            ("clear", { $0.clear() }, .workspace(workspace.id))
        ]
        for (name, intent, surface) in intents {
            let model = makeSelection()
            model.openWorkspace(workspace)
            model.openAllTasks()
            intent(model)
            #expect(model.globalPage == nil, "\(name)")
            #expect(model.activeSurface == surface, "\(name)")
        }
    }

    @Test("All capabilities is such a page too, and one takes the place of the other")
    func allCapabilities() {
        let workspace = makeWorkspace()
        let task = makeTask(in: workspace)
        let model = makeSelection()
        model.openTask(task)
        model.openAllCapabilities()
        #expect(model.activeSurface == .globalPage(.allCapabilities))
        #expect(model.selectedTask == nil)
        #expect(model.selectedWorkspace === workspace)
        #expect(model.newTaskComposerWorkspaceID == nil)

        model.openAllTasks()
        #expect(model.globalPage == .allTasks)
        model.openAllCapabilities()
        model.openTask(nil)
        model.clearWorkspaceAppSurface()
        #expect(model.globalPage == .allCapabilities)

        // Back to the page of the workspace that a capability was opened from.
        let request = model.sectionRequest
        model.openSection(.capabilities, in: workspace)
        #expect(model.activeSurface == .workspace(workspace.id))
        #expect(model.workspaceSection == .capabilities)
        #expect(model.sectionRequest == request + 1)

        let off = SceneSelectionModel()
        off.openWorkspace(workspace)
        off.openAllCapabilities()
        #expect(off.globalPage == nil)
    }

    @Test("To let go of a task or an app shows nothing by itself, so the page stays")
    func intentsThatKeepIt() {
        let model = makeSelection()
        model.openWorkspace(makeWorkspace())
        model.openAllTasks()
        model.openTask(nil)
        model.clearWorkspaceAppSurface()
        #expect(model.globalPage == .allTasks)
        model.openAllTasks()
        #expect(model.globalPage == .allTasks)
    }

    @Test("New task from the page opens the composer of the chosen workspace")
    func newTaskFromThePage() {
        let model = makeSelection()
        let chosen = makeWorkspace("Example site")
        model.openWorkspace(makeWorkspace())
        model.openSection(.routines)
        model.openAllTasks()
        let cursor = model.composerFocusRequest
        // The window lets go of the open task first.
        model.openTask(nil)
        model.composeTask(workspace: chosen)
        #expect(model.newTaskComposerWorkspaceID == chosen.id)
        #expect(model.workspaceSection == .tasks)
        #expect(model.composerFocusRequest == cursor + 1)
    }

    @Test("A link or a notification ends it, for a workspace and for a task")
    func links() {
        let workspace = makeWorkspace()
        let task = makeTask(in: makeWorkspace("Example site"))
        let model = makeSelection()
        model.openWorkspace(workspace)

        model.openAllTasks()
        model.apply(coordinator(model).open(workspace: workspace))
        #expect(model.globalPage == nil)
        #expect(model.workspaceSection == .overview)

        model.openAllTasks()
        model.apply(coordinator(model).open(task: task))
        #expect(model.globalPage == nil)
        #expect(model.activeSurface == .task(task.id))
    }

    @Test("A new and an imported workspace end it; an import without one does not")
    func newWorkspaces() {
        let model = makeSelection()
        model.openWorkspace(makeWorkspace())
        model.openAllTasks()
        model.apply(coordinator(model).importWorkspace(nil))
        #expect(model.globalPage == .allTasks)
        let created = makeWorkspace("Created")
        model.apply(coordinator(model).create(workspace: created))
        #expect(model.activeSurface == .workspace(created.id))

        model.openAllTasks()
        let imported = makeWorkspace("Imported")
        model.apply(coordinator(model).importWorkspace(imported))
        #expect(model.activeSurface == .workspace(imported.id))

        let first = makeSelection()
        first.openAllTasks()
        #expect(first.globalPage == .allTasks)
        first.apply(coordinator(first).create(workspace: created))
        #expect(first.activeSurface == .workspace(created.id))
    }

    @Test("It stays when the list of workspaces changes, also when the selected one is deleted")
    func deletedWorkspaces() throws {
        let container = try ModelContainer(
            for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        let selected = makeWorkspace()
        let next = makeWorkspace("Example site")
        let last = makeWorkspace("Example archive")
        for workspace in [selected, next, last] { context.insert(workspace) }
        try context.save()
        let model = makeSelection()
        model.openWorkspace(selected)
        model.openAllTasks()

        // The list loads again and restores the same one.
        model.apply(coordinator(model).restore(workspace: selected))
        #expect(model.globalPage == .allTasks)

        func delete(_ workspace: Workspace, next: Workspace?) throws {
            let coordinator = coordinator(model)
            let update = coordinator.delete(workspace: workspace, nextWorkspace: next)
            context.delete(workspace)
            try context.save()
            model.apply(update)
            #expect(model.globalPage == .allTasks)
            #expect(model.selectedWorkspace === next)
        }
        // Another one, then the selected one, then the last one.
        try delete(last, next: selected)
        try delete(selected, next: next)
        try delete(next, next: nil)
        #expect(model.newTaskComposerWorkspaceID == nil)
    }

    @Test("An import that replaces the selected workspace ends it")
    func replacedWorkspace() throws {
        let container = try ModelContainer(
            for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        let selected = makeWorkspace()
        context.insert(selected)
        try context.save()
        let model = makeSelection()
        model.openWorkspace(selected)
        model.openAllTasks()

        let replacement = makeWorkspace()
        replacement.id = selected.id
        let coordinator = coordinator(model)
        context.delete(selected)
        context.insert(replacement)
        try context.save()
        model.apply(coordinator.importWorkspace(replacement))
        #expect(model.activeSurface == .workspace(replacement.id))
    }

    @Test("Without workspace navigation it does not exist, and it ends when that goes off")
    func switchedOff() {
        let model = SceneSelectionModel()
        let workspace = makeWorkspace()
        model.openWorkspace(workspace)
        model.composeTask()
        model.openAllTasks()
        #expect(model.globalPage == nil)
        #expect(model.activeSurface == .taskComposer(workspace.id))

        model.usesWorkspaceSections = true
        model.openAllTasks()
        #expect(model.globalPage == .allTasks)
        model.usesWorkspaceSections = false
        #expect(model.globalPage == nil)
        #expect(model.activeSurface == .workspace(workspace.id))
        #expect(model.newTaskComposerWorkspaceID == workspace.id)
        model.usesWorkspaceSections = true
        #expect(model.globalPage == nil)
    }
}
