import CoreGraphics
import Foundation
import Testing
import ASTRAModels
@testable import ASTRA

@Suite("Workspace header")
@MainActor
struct WorkspaceHeaderModelTests {
    // MARK: Pages

    @Test("Apps is a page only when the workspace has one")
    func visiblePages() {
        #expect(WorkspaceSection.visible(hasApps: false).map(\.title)
            == ["Overview", "Tasks", "Files", "Context", "Capabilities", "Routines"])
        #expect(WorkspaceSection.visible(hasApps: true).map(\.title)
            == ["Overview", "Tasks", "Apps", "Files", "Context", "Capabilities", "Routines"])
    }

    @Test("A page shows its number only when there is something to count")
    func counts() {
        var model = makeModel()
        model.sections = WorkspaceSection.visible(hasApps: true)
        model.counts = [.tasks: 30, .apps: 2, .capabilities: 0, .files: 4, .context: 1, .overview: 9]
        #expect(model.count(for: .tasks) == 30)
        #expect(model.count(for: .apps) == 2)
        #expect(model.count(for: .capabilities) == nil)
        #expect(model.count(for: .routines) == nil)
        // Pages that are not lists of one kind of thing never show a number.
        #expect(model.count(for: .files) == nil)
        #expect(model.count(for: .context) == nil)
        #expect(model.count(for: .overview) == nil)
    }

    @Test("New task is not offered on the pages that hold the composer")
    func newTaskButton() {
        var model = makeModel()
        for section in WorkspaceSection.allCases {
            model.selectedSection = section
            #expect(model.showsNewTask == ![.overview, .tasks].contains(section))
        }
        model.selectedSection = .tasks
        model.openTask = WorkspaceHeaderTask(task: makeTask(status: .completed))
        #expect(model.showsNewTask)
    }

    @Test("The list of pages opens on the board from a task, and on the current page elsewhere")
    func pageList() {
        var model = makeModel()
        model.selectedSection = .context
        model.counts = [.tasks: 3]
        #expect(model.pickerSelection == .context)
        #expect(model.pickerItems.map(\.title).contains("Tasks"))

        model.openTask = WorkspaceHeaderTask(task: makeTask(status: .running))
        #expect(model.pickerSelection == .tasks)
        let board = model.pickerItems.first { $0.section == .tasks }
        #expect(board?.title == "Board")
        #expect(board?.count == 3)
        #expect(model.pickerItems.map(\.section) == model.sections)
    }

    @Test("Arrows in the list of pages stop at both ends")
    func pageListMovement() {
        let items = makeModel().pickerItems
        #expect(WorkspaceSectionPickerItem.moved(from: .tasks, by: 1, in: items) == .files)
        #expect(WorkspaceSectionPickerItem.moved(from: .tasks, by: -1, in: items) == .overview)
        #expect(WorkspaceSectionPickerItem.moved(from: .overview, by: -1, in: items) == .overview)
        #expect(WorkspaceSectionPickerItem.moved(from: .routines, by: 1, in: items) == .routines)
        // The last app was deleted while its page was selected.
        #expect(WorkspaceSectionPickerItem.moved(from: .apps, by: 1, in: items) == .overview)
        #expect(WorkspaceSectionPickerItem.moved(from: .apps, by: 1, in: []) == .apps)
    }

    @Test("The workspace menu exists only when it has an action")
    func workspaceMenu() {
        var actions = WorkspaceHeaderActions(openSection: { _ in }, newTask: {})
        #expect(!actions.hasWorkspaceMenu)
        actions.toggleWorkspaceStar = {}
        #expect(actions.hasWorkspaceMenu)
    }

    // MARK: The open task

    @Test("The state uses the words the board uses", arguments: [
        (TaskStatus.queued, "Queued"),
        (.running, "Running"),
        (.pendingUser, "Needs input"),
        (.completed, "Run finished"),
        (.failed, "Run failed"),
        (.cancelled, "Cancelled"),
        (.budgetExceeded, "Budget hit"),
        (.draft, "Draft")
    ])
    func stateWords(status: TaskStatus, expected: String) {
        let state = WorkspaceHeaderTaskState.resolve(status: status, isDone: false)
        #expect(state.title == expected)
        #expect(state.needsPerson == (status == .pendingUser))
    }

    @Test("A closed task says Closed, whatever its last run did, unless it runs again")
    func closedState() {
        for status in [TaskStatus.completed, .failed, .cancelled, .budgetExceeded, .pendingUser] {
            #expect(WorkspaceHeaderTaskState.resolve(status: status, isDone: true).title == "Closed")
        }
        #expect(WorkspaceHeaderTaskState.resolve(status: .running, isDone: true).title == "Running")
    }

    @Test("A message that waits or starts wins over the last outcome")
    func activityWins() {
        func title(_ kind: TaskActivityPresentation.Kind) -> String {
            WorkspaceHeaderTaskState.resolve(status: .completed, isDone: false, activity: activity(kind)).title
        }
        #expect(title(.idle) == "Run finished")
        #expect(title(.running) == "Running")
        #expect(title(.starting) == "Starting")
        #expect(title(.waitingForWorker) == "Waiting for a worker")
        #expect(title(.waitingForResource) == "Waiting for resource")
    }

    @Test("A question in the middle of a run needs the person")
    func asksWhileRunning() {
        let state = WorkspaceHeaderTaskState.resolve(status: .pendingUser, isDone: false, activity: activity(.running))
        #expect(state.title == "Needs input" && state.needsPerson)
        #expect(WorkspaceHeaderTaskState.resolve(status: .pendingUser, isDone: true, activity: activity(.running)).title == "Running")
    }

    @Test("Close task is offered only for a finished task in review")
    func closing() {
        for status in [TaskStatus.completed, .failed, .cancelled, .budgetExceeded] {
            #expect(WorkspaceHeaderTask.canClose(status: status, isDone: false))
            #expect(!WorkspaceHeaderTask.canClose(status: status, isDone: true))
        }
        for status in [TaskStatus.pendingUser, .running, .queued, .draft] {
            #expect(!WorkspaceHeaderTask.canClose(status: status, isDone: false))
        }
        // The person's next message has not run yet.
        #expect(!WorkspaceHeaderTask.canClose(status: .completed, isDone: false, activity: activity(.waitingForWorker)))
        #expect(WorkspaceHeaderTask.canClose(status: .completed, isDone: false, activity: activity(.idle)))
    }

    @Test("Reopen task is offered only for a closed task, and never beside Close task")
    func reopening() {
        #expect(WorkspaceHeaderTask.canReopen(status: .completed, isDone: true))
        #expect(!WorkspaceHeaderTask.canReopen(status: .completed, isDone: false))
        #expect(!WorkspaceHeaderTask.canReopen(status: .running, isDone: true))

        let task = makeTask(status: .completed)
        var shown = WorkspaceHeaderTask(task: task)
        #expect(shown.canClose && !shown.canReopen)
        task.isDone = true
        shown = WorkspaceHeaderTask(task: task)
        #expect(!shown.canClose && shown.canReopen)
        #expect(shown.title == task.title)
    }

    @Test("The strip over the composer never repeats the button of the header", arguments: TaskStatus.allCases, [false, true])
    func stripKeepsWhatTheHeaderLacks(status: TaskStatus, isDone: Bool) {
        let header = WorkspaceHeaderTask.canClose(status: status, isDone: isDone)
            || WorkspaceHeaderTask.canReopen(status: status, isDone: isDone)
        let changesNow = status != .running && status != .draft
        #expect(WorkspaceHeaderTask.stripTogglesDone(status: status, isDone: isDone, isInWorkspace: true)
            == (changesNow && !header))
        // The row of a task without a workspace has only its name.
        #expect(WorkspaceHeaderTask.stripTogglesDone(status: status, isDone: isDone, isInWorkspace: false) == changesNow)
    }

    @Test("A task that asks for input can still be closed beside its question")
    func stripClosesTaskThatAsks() {
        #expect(WorkspaceHeaderTask.stripTogglesDone(status: .pendingUser, isDone: false, isInWorkspace: true))
        #expect(!WorkspaceHeaderTask.stripTogglesDone(status: .completed, isDone: false, isInWorkspace: true))
        #expect(!WorkspaceHeaderTask.stripTogglesDone(status: .completed, isDone: true, isInWorkspace: true))
    }

    @Test("A rename saves a trimmed name that is new, and nothing else")
    func renaming() {
        #expect(WorkspaceHeaderTask.renamed(from: "Report", to: "  Weekly report \n") == "Weekly report")
        #expect(WorkspaceHeaderTask.renamed(from: "Report", to: " Report ") == nil)
        #expect(WorkspaceHeaderTask.renamed(from: "Report", to: "   ") == nil)
    }

    // MARK: Narrow windows

    @Test("Each step gives up more than the one before, and none gives something back")
    func stepsOnlyGiveUp() {
        for steps in [WorkspaceHeaderStep.sections, WorkspaceHeaderStep.task, WorkspaceHeaderStep.routine] {
            #expect(steps.map(\.id) == Array(steps.indices))
            for (wide, narrow) in zip(steps, steps.dropFirst()) {
                #expect(wide != narrow)
                #expect(wide.showsCounts || !narrow.showsCounts)
                #expect(wide.showsButtonWords || !narrow.showsButtonWords)
                #expect(wide.showsStateWords || !narrow.showsStateWords)
                #expect(wide.showsState || !narrow.showsState)
                #expect(wide.showsTabs || !narrow.showsTabs)
                #expect((wide.workspaceNameWidth ?? 0) >= (narrow.workspaceNameWidth ?? 0))
                #expect(wide.taskTitleWidth >= narrow.taskTitleWidth)
            }
        }
    }

    @Test("Without a task the row gives up counts, then the long name, then words, then tabs")
    func sectionStepOrder() throws {
        let steps = WorkspaceHeaderStep.steps(isTaskOpen: false)
        let noCounts = try #require(steps.firstIndex { !$0.showsCounts })
        let full = try #require(steps[0].workspaceNameWidth)
        let shortName = try #require(steps.firstIndex { ($0.workspaceNameWidth ?? 0) < full })
        let noWords = try #require(steps.firstIndex { !$0.showsButtonWords })
        let noTabs = try #require(steps.firstIndex { !$0.showsTabs })
        #expect(noCounts < shortName)
        #expect(shortName < noWords)
        #expect(noWords < noTabs)
        #expect(noTabs == steps.count - 1)
        // The name of the workspace is what this row is for.
        #expect(steps.allSatisfy { $0.workspaceNameWidth != nil })
    }

    @Test("With a task the row gives up long names, then the words of buttons, then the state's words")
    func taskStepOrder() throws {
        let steps = WorkspaceHeaderStep.steps(isTaskOpen: true)
        let shortTitle = try #require(steps.firstIndex { $0.taskTitleWidth < steps[0].taskTitleWidth })
        let noWords = try #require(steps.firstIndex { !$0.showsButtonWords })
        let noStateWords = try #require(steps.firstIndex { !$0.showsStateWords })
        #expect(shortTitle < noWords)
        #expect(noWords < noStateWords)
        // The icon of the state says it without words, and it goes last.
        #expect(steps.firstIndex { !$0.showsState } == steps.count - 1)
        // A title never disappears.
        #expect(steps.allSatisfy { $0.taskTitleWidth > 0 })
    }

    @Test("A name asks for little, takes the room it gets, and never more than it needs")
    func nameWidth() {
        typealias Name = WorkspaceHeaderNameLayout
        // Measured for its ideal size: a long name does not push the buttons out.
        #expect(Name.width(full: 900, minimum: 120, offered: nil) == 120)
        #expect(Name.width(full: 60, minimum: 120, offered: nil) == 60)
        // Laid out with room to spare, or with too little.
        #expect(Name.width(full: 900, minimum: 120, offered: 400) == 400)
        #expect(Name.width(full: 300, minimum: 120, offered: 400) == 300)
        #expect(Name.width(full: 900, minimum: 120, offered: 0) == 120)
    }

    // MARK: Fixtures

    private func makeModel() -> WorkspaceHeaderModel {
        WorkspaceHeaderModel(workspaceID: UUID(), workspaceName: "Sample data")
    }

    private func makeTask(status: TaskStatus) -> AgentTask {
        let task = AgentTask(title: "Weekly report", goal: "Write the weekly report")
        task.status = status
        return task
    }

    private func activity(_ kind: TaskActivityPresentation.Kind) -> TaskActivityPresentation {
        TaskActivityPresentation(taskID: UUID(), kind: kind, request: nil)
    }
}
