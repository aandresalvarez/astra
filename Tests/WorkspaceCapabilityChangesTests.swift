import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// What a press on the Capabilities page does, and what it leaves behind.
@Suite("Workspace capability changes")
@MainActor
struct WorkspaceCapabilityChangesTests {
    private typealias Changes = WorkspaceCapabilityChanges

    /// Retained for the process: a released container traps a later suite.
    private static var retained: [ModelContainer] = []

    private struct Refused: LocalizedError {
        var errorDescription: String? { "The change could not be saved." }
    }

    private final class Clock {
        var now: TimeInterval = 100
    }

    // MARK: One change

    @Test("After a failure the row says why, and the stored state is read again")
    func failure() {
        let changes = Changes()
        var reads = 0
        let outcome = changes.run("row", save: { throw Refused() }, show: { reads += 1 })
        #expect(outcome == .failed(.init(text: Changes.describe(Refused()).text, isFailure: true)))
        #expect(changes.messages["row"]?.isFailure == true)
        #expect(changes.messages["row"]?.text.isEmpty == false)
        #expect(reads == 1)

        // The next press of that row starts clean.
        #expect(changes.run("row", save: {}, show: { reads += 1 }) == .saved)
        #expect(changes.messages["row"] == nil)
        #expect(reads == 2)
    }

    @Test("A change that may be saved is no failure, and its row says so until that change is finished")
    func maybeSaved() {
        let changes = Changes(), operation = UUID()
        changes.run("row", save: { throw PluginOperationProblem.commitUncertain(operation) }, show: {})
        changes.run("blocked", save: { throw CapabilityConnectionError.finishFirst }, show: {})
        changes.run("other", save: { throw Refused() }, show: {})
        #expect(changes.messages["row"]?.isFailure == false)
        #expect(changes.messages["blocked"]?.isFailure == true)

        changes.forgetFinished(waiting: [operation], filesWait: false)
        changes.forgetFinished(waiting: [], filesWait: true)
        #expect(changes.messages.count == 3)
        // The change of the row is finished, and one of another page is not.
        changes.forgetFinished(waiting: [UUID()], filesWait: false)
        #expect(Set(changes.messages.keys) == ["blocked", "other"])
        changes.forgetFinished(waiting: [], filesWait: false)
        #expect(Set(changes.messages.keys) == ["other"])
    }

    @Test("The second press of a double click does not turn the switch back")
    func doublePress() {
        let clock = Clock()
        let changes = Changes(now: { clock.now })
        var saves = 0
        func press(at time: TimeInterval?, lasting: TimeInterval = 0) -> Changes.Outcome {
            changes.run("row", pressedAt: time, save: { saves += 1; clock.now += lasting }, show: {})
        }
        #expect(press(at: 100, lasting: 0.4) == .saved)
        // It waited while the first one was saved.
        #expect(press(at: 100.2) == .ignored)
        #expect(saves == 1)
        // A real second press, and one of VoiceOver, which has no event of its own.
        #expect(press(at: 100.45) == .saved)
        #expect(press(at: nil) == .saved)
        clock.now += 5
        #expect(press(at: 100.2) == .saved)
        #expect(saves == 4)
    }

    @Test("A change inside a change does nothing")
    func pressDuringASave() {
        let changes = Changes()
        var inner: Changes.Outcome?
        changes.run("row", save: { inner = changes.run("row", save: {}, show: {}) }, show: {})
        #expect(inner == .ignored)
    }

    // MARK: The page

    @MainActor
    private struct Page {
        let workspace: Workspace
        let rows: WorkspaceShellCapabilityRows
        let state = WorkspaceCapabilityPageState()
        let actions: WorkspaceCapabilityActions
        let store = Store()

        /// How a change ends, and the projects that reached it.
        final class Store {
            var error: Error?
            var projects: [String] = []

            func check() throws { if let error { throw error } }
        }

        init(error: Error? = nil, routes: WorkspaceCapabilityRoutes? = nil) throws {
            let container = try ModelContainer(
                for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
            )
            WorkspaceCapabilityChangesTests.retained.append(container)
            workspace = Workspace(name: "Example reports", primaryPath: "")
            container.mainContext.insert(workspace)
            workspace.testEnabledCapabilityIDs = ["github-workflow"]
            rows = WorkspaceShellCapabilityRows()
            rows.keep(
                ApprovedCapabilitiesSnapshot(packages: PluginCatalog.builtInPackages, records: [], packPolicy: .empty),
                for: workspace.id
            )
            rows.rebuild(for: workspace)
            store.error = error
            let store = store
            actions = WorkspaceCapabilityActions(
                workspace: workspace, rows: rows, directory: nil, state: state,
                routes: routes ?? .onlyManage {},
                writer: WorkspaceCapabilityWriter(
                    setConnection: { _, _, _, _ in try store.check() },
                    setCapability: { package, on, workspace in
                        try store.check()
                        WorkspaceCapabilityActivation.mutate(workspace) {
                            $0.capabilityIDs = $0.capabilityIDs.filter { $0 != package.id } + (on ? [package.id] : [])
                        }
                    },
                    setOwn: { _, _, _, _ in try store.check() },
                    makeDefault: { _, _, _ in try store.check() },
                    setProjects: { projects, _, _, _ in
                        try store.check()
                        store.projects.append(projects)
                    },
                    update: { _ in try store.check() }
                ),
                press: { nil }
            )
        }

        func group(_ id: String) throws -> WorkspaceCapabilityGroup {
            let facts = try #require(rows.facts(of: workspace))
            return try #require(WorkspaceCapabilityGroup.all(in: facts, library: .init()).first { $0.id == id })
        }
    }

    @Test("The number on the tab, the Overview and the switch change in the same call")
    func oneMoment() throws {
        let page = try Page()
        #expect(page.rows[page.workspace]?.map(\.id) == ["github-workflow"])
        page.actions.turn(try page.group("github-workflow"), on: false)
        #expect(page.rows[page.workspace] == [])
        #expect(page.rows.isCurrent(for: page.workspace))
        #expect(try page.group("github-workflow").item.isOn == false)
        page.actions.turn(try page.group("github-workflow"), on: true)
        #expect(page.rows[page.workspace]?.count == 1)
    }

    @Test("A refused change leaves every switch as it was")
    func refusedChange() throws {
        let page = try Page(error: Refused())
        let before = page.rows.facts(of: page.workspace)
        page.actions.turn(try page.group("github-workflow"), on: false)
        #expect(page.rows.facts(of: page.workspace) == before)
        #expect(page.state.changes.messages["github-workflow"]?.isFailure == true)
    }

    private static let connection = WorkspaceCapabilityGroup.Connection(id: UUID(), name: "Team Jira", address: "")
    private static let jira = WorkspaceCapabilityGroup(
        item: .init(
            id: "jira-workflow", name: "Jira", symbolName: "", detail: "",
            source: .package(takesConnections: true), isOn: true
        ),
        connections: [connection]
    )

    @Test("Projects that are not saved are said in their field, and once")
    func projects() throws {
        let connection = Self.connection, group = Self.jira
        let refused = try Page(error: Refused())
        #expect(refused.actions.setProjects("ENG", for: connection, of: group)?.isEmpty == false)
        #expect(refused.state.changes.messages.isEmpty)
        // The field is there and holds the text, so nothing waits under the row.
        #expect(refused.rows.unsavedProjects(of: connection.id, in: refused.workspace.id) == nil)
        #expect(try Page().actions.setProjects("ENG", for: connection, of: group) == nil)
        let unsure = try Page(error: PluginOperationProblem.commitUncertain(UUID()))
        #expect(unsure.actions.setProjects("ENG", for: connection, of: group) == nil)
        #expect(unsure.state.changes.messages[connection.id.uuidString]?.isFailure == false)
        #expect(unsure.rows.unsavedProjects(of: connection.id, in: unsure.workspace.id) == nil)
    }

    @Test("Projects that are refused after their field left wait in the row, also at the next visit")
    func lateProjects() throws {
        let connection = Self.connection, group = Self.jira
        let page = try Page(error: Refused())
        let reason = try #require(page.actions.setProjects("ENG, OPS", for: connection, of: group))
        page.actions.keepUnsavedProjects(of: connection, reason: reason)
        let kept = try #require(page.rows.unsavedProjects(of: connection.id, in: page.workspace.id))
        #expect(kept == .init(text: "ENG, OPS", reason: reason))
        #expect(WorkspaceCapabilityWords.unsavedProjects(kept).contains("ENG, OPS"))
        #expect(WorkspaceCapabilityWords.unsavedProjects(kept).contains(reason))
        #expect(page.rows.unsavedProjects(of: connection.id, in: UUID()) == nil)

        // A new visit has a new state, and the rows of the window are the same.
        let visit = WorkspaceCapabilityActions(
            workspace: page.workspace, rows: page.rows, directory: nil, state: WorkspaceCapabilityPageState(),
            routes: .onlyManage {}, writer: page.actions.writer, press: { nil }
        )
        visit.saveUnsavedProjects(of: connection, in: group)
        #expect(page.rows.unsavedProjects(of: connection.id, in: page.workspace.id) == kept)
        page.store.error = nil
        visit.saveUnsavedProjects(of: connection, in: group)
        #expect(page.store.projects == ["ENG, OPS"])
        #expect(page.rows.unsavedProjects(of: connection.id, in: page.workspace.id) == nil)
    }

    @Test("Refused projects go when the person discards them or types others")
    func lateProjectsGo() throws {
        let connection = Self.connection, group = Self.jira
        let page = try Page(error: Refused())
        func leaveField(with text: String) {
            guard let reason = page.actions.setProjects(text, for: connection, of: group) else { return }
            page.actions.keepUnsavedProjects(of: connection, reason: reason)
        }
        func waiting() -> String? { page.rows.unsavedProjects(of: connection.id, in: page.workspace.id)?.text }
        leaveField(with: "ENG")
        page.actions.discardUnsavedProjects(of: connection)
        #expect(waiting() == nil)

        leaveField(with: "ENG")
        leaveField(with: "OPS")
        #expect(waiting() == "OPS")
        page.store.error = nil
        leaveField(with: "SUP")
        #expect(waiting() == nil)
        #expect(page.store.projects == ["SUP"])

        // An emptied field is a change too.
        #expect(!WorkspaceCapabilityWords.unsavedProjects(.init(text: "", reason: "No.")).contains(": ."))
    }

    @Test("What a person made opens its own editor, and a capability unfolds in its place")
    func openRows() throws {
        var edited: [String] = []
        var routes = WorkspaceCapabilityRoutes.onlyManage { edited.append("manage") }
        routes.editOwn = { tab, id in edited.append("\(tab) \(id != nil)") }
        let page = try Page(routes: routes)
        func group(_ source: WorkspaceCapabilityFacts.Source, _ obstacle: WorkspaceCapabilityFacts.Obstacle? = nil)
            -> WorkspaceCapabilityGroup {
            WorkspaceCapabilityGroup(
                item: .init(
                    id: "example", name: "Example", symbolName: "", detail: "", source: source, isOn: true,
                    obstacle: obstacle
                ),
                connections: []
            )
        }
        page.actions.open(group(.own(.skill, UUID(), isShared: false)))
        page.actions.open(group(.own(.connector, UUID(), isShared: true)))
        page.actions.open(group(.own(.tool, UUID(), isShared: true)))
        page.actions.open(group(.package(takesConnections: false), .missing))
        #expect(edited == ["skills true", "connectors true", "tools true", "manage"])
        #expect(page.state.openRow == nil)

        page.actions.open(group(.package(takesConnections: false)))
        #expect(page.state.openRow == "example")
        page.actions.open(group(.package(takesConnections: false)))
        #expect(page.state.openRow == nil)

        // In an archived workspace only the last kind has something to read.
        #expect(WorkspaceCapabilityActions.opensInPlace(group(.package(takesConnections: false))))
        #expect(!WorkspaceCapabilityActions.opensInPlace(group(.package(takesConnections: false), .missing)))
        #expect(!WorkspaceCapabilityActions.opensInPlace(group(.own(.skill, UUID(), isShared: false))))
    }

    @Test("Nothing is turned on or off in an archived workspace")
    func archivedWorkspace() throws {
        let page = try Page()
        page.workspace.archivedAt = Date()
        page.actions.turn(try page.group("github-workflow"), on: false)
        #expect(page.workspace.enabledCapabilityIDs == ["github-workflow"])
        #expect(page.actions.setProjects("ENG", for: Self.connection, of: Self.jira) != nil)
        #expect(page.store.projects.isEmpty)
        #expect(page.state.changes.messages.isEmpty)
    }
}

extension WorkspaceCapabilityRoutes {
    /// Every way out of the page does the same.
    static func onlyManage(_ manage: @escaping () -> Void) -> WorkspaceCapabilityRoutes {
        WorkspaceCapabilityRoutes(
            openAll: { _ in manage() }, openCapability: { _, _ in manage() },
            openConnection: { _, _, _ in manage() }, addConnection: { _, _ in manage() },
            editOwn: { _, _ in manage() }, manage: manage
        )
    }
}
