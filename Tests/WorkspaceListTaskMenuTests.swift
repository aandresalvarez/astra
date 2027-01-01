import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

@Suite("The menu of a task in a list")
@MainActor
struct WorkspaceListTaskMenuTests {
    private final class Log {
        var lines: [String] = []
    }

    private func actions(_ log: Log) -> WorkspaceShellHeaderActions {
        WorkspaceShellHeaderActions(
            openSection: { _ in }, newTask: {}, renameWorkspace: { _ in }, editWorkspace: { _ in },
            archiveWorkspace: { _ in }, restoreWorkspace: { _ in }, deleteWorkspaceForever: { _ in },
            openTask: { _ in }, toggleTaskDone: { log.lines.append("done \($0.title)") }, toggleDetails: {},
            runTask: { log.lines.append("run \($0.title)") }, cancelTask: { log.lines.append("cancel \($0.title)") },
            cancelQueuedMessage: { task, _ in log.lines.append("withdraw \(task.title)") },
            retryTask: { log.lines.append("retry \($0.title)") }, deleteTask: { log.lines.append("delete \($0.title)") }
        )
    }

    private func listMenu(_ log: Log = Log()) -> WorkspaceListTaskMenu {
        WorkspaceListTaskMenu(actions: actions(log), activityModel: WorkspaceBarActivityModel())
    }

    @Test("It does what the menu of the open task does, and closes and opens the task")
    func performs() throws {
        let fixture = try RoutineFixture()
        let failed = fixture.task("Report", .failed)
        let log = Log()
        let menu = try #require(listMenu(log).menu(for: failed, rename: { log.lines.append("rename") }))
        #expect(menu.items == [.rename, .pin, .close, .retry])
        for item in menu.items { menu.perform(item) }
        // The list pins by itself.
        #expect(log.lines == ["rename", "done Report", "retry Report"])
        failed.isDone = true
        #expect(listMenu().menu(for: failed, rename: {})?.items == [.rename, .pin, .reopen, .retry])
    }

    @Test("It offers nothing for a task of the archive and for one that is gone")
    func nothingToOffer() throws {
        let fixture = try RoutineFixture()
        let task = fixture.task("Report")
        let gone = fixture.task("Gone")
        try fixture.context.save()
        #expect(listMenu().menu(for: task, rename: {}) != nil)
        fixture.workspace.archivedAt = Date()
        #expect(listMenu().menu(for: task, rename: {}) == nil)
        fixture.workspace.archivedAt = nil
        fixture.context.delete(gone)
        try fixture.context.save()
        #expect(listMenu().menu(for: gone, rename: {}) == nil)
    }

    @Test("A new name is saved without the spaces around it, and an empty one is not")
    func rename() async throws {
        let fixture = try RoutineFixture()
        let task = fixture.task("Report")
        task.updatedAt = .distantPast
        #expect(!TaskRenaming.rename(task, to: "  ", in: fixture.context))
        #expect(!TaskRenaming.rename(task, to: "Report ", in: fixture.context))
        #expect(task.updatedAt == .distantPast)
        #expect(TaskRenaming.rename(task, to: " Weekly report ", in: fixture.context))
        #expect(task.title == "Weekly report")
        #expect(task.updatedAt > .distantPast)
        let saved = ModelContext(fixture.container)
        #expect(try saved.fetch(FetchDescriptor<AgentTask>()).map(\.title) == ["Weekly report"])
        await fixture.finish()
    }
}
