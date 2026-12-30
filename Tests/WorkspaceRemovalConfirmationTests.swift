import SwiftUI
import Testing
import ASTRAModels
@testable import ASTRA

@Suite("Workspace removal confirmation")
@MainActor
struct WorkspaceRemovalConfirmationTests {
    @Test("Cancel and presentation dismissal clear the pending workspace without deleting it")
    func cancellation() {
        let box = PendingWorkspace()
        var removed: [UUID] = []
        let confirmation = WorkspaceRemovalConfirmation(pendingWorkspace: box.binding) { removed.append($0.id) }
        box.value = Workspace(name: "Project", primaryPath: "/tmp/project")
        #expect(confirmation.isPresented.wrappedValue)
        confirmation.cancel()
        #expect(box.value == nil)
        #expect(removed.isEmpty)
        box.value = Workspace(name: "Other", primaryPath: "/tmp/other")
        confirmation.isPresented.wrappedValue = false
        #expect(box.value == nil)
        #expect(removed.isEmpty)
    }

    @Test("Only explicit confirmation removes the pending workspace, once")
    func confirmation() {
        let box = PendingWorkspace()
        let workspace = Workspace(name: "Project", primaryPath: "/tmp/project")
        box.value = workspace
        var removed: [UUID] = []
        let confirmation = WorkspaceRemovalConfirmation(pendingWorkspace: box.binding) { removed.append($0.id) }
        #expect(removed.isEmpty)
        confirmation.confirm()
        #expect(removed == [workspace.id])
        #expect(box.value == nil)
        #expect(!confirmation.isPresented.wrappedValue)
        confirmation.confirm()
        #expect(removed == [workspace.id])
    }

    @Test("The pending workspace is forgotten before it is deleted")
    func forgetsBeforeDeleting() {
        let box = PendingWorkspace()
        box.value = Workspace(name: "Project", primaryPath: "/tmp/project")
        var pendingDuringRemoval: Bool?
        let confirmation = WorkspaceRemovalConfirmation(pendingWorkspace: box.binding) { _ in
            pendingDuringRemoval = box.value != nil
        }
        confirmation.confirm()
        #expect(pendingDuringRemoval == false)
    }

    @Test("The question names the workspace, what goes, what stays and where it is")
    func question() {
        let question = WorkspaceRemovalQuestion(workspaceName: "Project", taskCount: 43, folder: "~/Example/project")
        #expect(question.title == "Remove “Project” from ASTRA?")
        #expect(question.message == """
        ASTRA deletes this workspace with its 43 tasks, its settings and its saved keys. You can’t undo this.

        Your files stay on this Mac, in ~/Example/project.
        """)
        #expect(WorkspaceRemovalQuestion.verb == "Remove")
    }

    @Test("The question counts tasks and folders in plain words", arguments: [
        (0, 0, "with its settings and", "in ~/a."),
        (1, 1, "with its task, its settings and", "in ~/a and its other folder."),
        (2, 3, "with its 2 tasks, its settings and", "in ~/a and its 3 other folders.")
    ])
    func counts(tasks: Int, otherFolders: Int, goes: String, stays: String) {
        let message = WorkspaceRemovalQuestion(
            workspaceName: "Project", taskCount: tasks, folder: "~/a", otherFolderCount: otherFolders
        ).message
        #expect(message.contains(goes))
        #expect(message.contains(stays))
    }

    @Test("It reads the tasks and folders of the workspace, a folder added twice once")
    func questionOfAWorkspace() {
        let workspace = Workspace(name: "Project", primaryPath: "/tmp/project")
        workspace.additionalPaths = ["/tmp/project", "/tmp/data"]
        workspace.tasks = [AgentTask(title: "One", goal: ""), AgentTask(title: "Two", goal: "")]
        #expect(WorkspaceRemovalQuestion(workspace) == WorkspaceRemovalQuestion(
            workspaceName: "Project", taskCount: 2, folder: "/tmp/project", otherFolderCount: 1
        ))
        let withoutFolder = Workspace(name: "Project", primaryPath: "")
        #expect(WorkspaceRemovalQuestion(withoutFolder).message.hasSuffix("Your files stay on this Mac."))
    }
}

@MainActor
private final class PendingWorkspace {
    var value: Workspace?
    var binding: Binding<Workspace?> {
        Binding(get: { self.value }, set: { self.value = $0 })
    }
}
