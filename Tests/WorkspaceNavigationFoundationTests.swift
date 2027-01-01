import Foundation
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRA

@Suite("Workspace navigation foundation")
@MainActor
struct WorkspaceNavigationFoundationTests {
    // MARK: The switch

    @Test("The preview is on by default in development builds only, and remembers a choice")
    func previewDefaultsByChannel() {
        let defaults = InMemoryDefaults()
        #expect(WorkspaceNavigationPreferences.isEnabled(in: defaults, channel: .development))
        #expect(!WorkspaceNavigationPreferences.isEnabled(in: defaults, channel: .production))

        WorkspaceNavigationPreferences.setEnabled(true, in: defaults)
        #expect(WorkspaceNavigationPreferences.isEnabled(in: defaults, channel: .production))
        WorkspaceNavigationPreferences.setEnabled(false, in: defaults)
        #expect(!WorkspaceNavigationPreferences.isEnabled(in: defaults, channel: .development))
    }

    @Test("An open window follows the switch")
    func modelFollowsTheSwitch() {
        let defaults = InMemoryDefaults()
        let model = WorkspaceNavigationPreviewModel(defaults: defaults, channel: .production)
        #expect(!model.isEnabled)
        WorkspaceNavigationPreferences.setEnabled(true, in: defaults)
        #expect(model.isEnabled)
    }

    // MARK: Letters and color

    @Test("Letters come from the first two words", arguments: [
        ("Sample Data Lake", "SD"),
        ("Tide 2 Backwards", "TB"),
        ("Release 2", "R2"),
        ("docs", "DO"),
        ("weekly-report", "WR"),
        ("  spaced   name ", "SN"),
        ("", "?"),
        ("—", "?")
    ])
    func letters(name: String, expected: String) {
        #expect(WorkspaceIdentity.letters(for: name) == expected)
    }

    @Test("A workspace keeps its color, and the colors are all used")
    func tintIsStable() throws {
        let id = try #require(UUID(uuidString: "6F0C2B1E-8C56-4E0B-9E0B-6B1C5C1D2A3F"))
        #expect(WorkspaceIdentity.automaticColor(for: id) == WorkspaceIdentity.automaticColor(for: id))
        let used = Set((0..<200).map { _ in WorkspaceIdentity.automaticColor(for: UUID()) })
        #expect(used == Set(WorkspaceTileColor.automatic))
    }

    // MARK: Sections

    @Test("Apps shows only in a workspace that has one")
    func visibleSections() {
        #expect(!WorkspaceSection.visible(hasApps: false).contains(.apps))
        #expect(WorkspaceSection.visible(hasApps: true) == WorkspaceSection.allCases)
    }

    @Test("Opening a workspace lands on its Overview, and opening a task belongs to Tasks")
    func sectionFollowsTheIntent() {
        let model = SceneSelectionModel()
        let first = Workspace(name: "First", primaryPath: "/tmp/first")
        let second = Workspace(name: "Second", primaryPath: "/tmp/second")
        model.openWorkspace(first)
        #expect(model.workspaceSection == .overview)

        model.openSection(.context)
        #expect(model.workspaceSection == .context)
        #expect(model.selectedWorkspace === first)

        model.openTask(AgentTask(title: "Task", goal: "Goal", workspace: second))
        #expect(model.workspaceSection == .tasks)
        #expect(model.selectedWorkspace === second)

        model.openSection(.capabilities)
        #expect(model.selectedTask == nil)
        #expect(model.selectedWorkspace === second)
        #expect(model.workspaceSection == .capabilities)
    }

    @Test("A new task keeps the page when it holds the composer, and goes to Tasks otherwise")
    func newTaskUsesAPageWithTheComposer() {
        let model = SceneSelectionModel()
        model.usesWorkspaceSections = true
        let workspace = Workspace(name: "First", primaryPath: "/tmp/first")
        model.openWorkspace(workspace)
        let before = model.composerFocusRequest

        model.composeTask()
        #expect(model.workspaceSection == .overview)
        #expect(model.composerFocusRequest == before + 1)
        #expect(model.newTaskComposerWorkspaceID == workspace.id)

        model.openSection(.routines)
        #expect(model.newTaskComposerWorkspaceID == nil)
        model.composeTask()
        #expect(model.workspaceSection == .tasks)
        #expect(model.newTaskComposerWorkspaceID == workspace.id)
    }

    @Test("Sections replace the composer screen only while the preview is on")
    func detailPresentationWithSections() {
        let workspace = Workspace(name: "Empty", primaryPath: "/tmp/empty")
        func resolve(_ usesSections: Bool, composing: Bool) -> ContentDetailPresentation {
            ContentDetailPresentation.resolve(
                selectedTask: nil, effectiveWorkspace: workspace, isComposingTask: composing,
                usesWorkspaceSections: usesSections
            )
        }
        #expect(resolve(false, composing: false) == .newTaskComposer)
        #expect(resolve(false, composing: true) == .newTaskComposer)
        #expect(resolve(true, composing: false) == .workspaceHome)
        #expect(resolve(true, composing: true) == .workspaceHome)
    }
}
