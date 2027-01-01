import Foundation
import SwiftData
import Testing
import ASTRAModels
@testable import ASTRA

@Suite("Where new tasks start")
@MainActor
struct WorkspaceNewTaskFolderTests {
    /// A repository with one worktree, as git leaves them on disk.
    private struct Folders {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-new-task-folder-\(UUID().uuidString)", isDirectory: true)

        init() throws {
            try write("ref: refs/heads/main", to: "site/.git/HEAD")
            try write("../..", to: "site/.git/worktrees/fix-login/commondir")
            try write("gitdir: \(path("site"))/.git/worktrees/fix-login", to: "fix-login/.git")
            try write("ref: refs/heads/main", to: "api/.git/HEAD")
            try write("Example", to: "notes/notes.md")
        }

        func path(_ name: String) -> String { root.appendingPathComponent(name).path }
        func remove() { try? FileManager.default.removeItem(at: root) }

        private func write(_ text: String, to name: String) throws {
            let url = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }

        func found(_ name: String, main: String = "site", added: [String] = []) -> WorkspaceNewTaskFolder? {
            WorkspaceNewTaskFolder(.init(path: path(name), primaryPath: path(main), additionalPaths: added.map(path)))
        }
    }

    @Test("It says whether the place is a worktree, another folder, or gone")
    func kinds() throws {
        let folders = try Folders()
        defer { folders.remove() }

        #expect(folders.found("fix-login")?.text == "New tasks start in the worktree “fix-login”.")
        #expect(folders.found("api", added: ["api"])?.text == "New tasks start in the folder “api”.")
        #expect(folders.found("old-branch")?.text == "The folder “old-branch” is gone, so new tasks start in the main folder.")
    }

    @Test("The only repository of a workspace is where tasks start anyway")
    func onlyRepository() throws {
        let folders = try Folders()
        defer { folders.remove() }

        #expect(folders.found("api", main: "notes", added: ["api"]) == nil)
        #expect(folders.found("api", main: "notes", added: ["api", "site"])?.kind == .folder)
        #expect(folders.found("fix-login", main: "notes", added: ["site"])?.kind == .worktree)
    }

    @Test("Back to the main folder is saved, and then there is nothing to say")
    func useMainFolder() async throws {
        let folders = try Folders()
        defer { folders.remove() }
        let fixture = try TaskDetailsFixture(primaryPath: folders.path("site"))
        let workspace = fixture.workspace
        #expect(WorkspaceNewTaskFolder.Choice(of: workspace) == nil)
        TaskCodeLocationPin.set(folders.path("fix-login"), workspace: workspace, task: nil)
        let task = try fixture.task("Fix the login", checkout: folders.path("fix-login"))

        let choice = try #require(WorkspaceNewTaskFolder.Choice(of: workspace))
        #expect(await WorkspaceNewTaskFolder.read(choice)?.kind == .worktree)
        WorkspaceNewTaskFolder.useMainFolder(of: workspace, modelContext: fixture.context)

        #expect(workspace.activeWorkingPath == nil)
        #expect(!fixture.context.hasChanges)
        #expect(WorkspaceNewTaskFolder.Choice(of: workspace) == nil)
        #expect(await WorkspaceNewTaskFolder.read(nil) == nil)
        #expect(task.executionRootPath == folders.path("fix-login"))
    }
}
