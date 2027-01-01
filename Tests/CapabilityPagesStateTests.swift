import Foundation
import Testing
@testable import ASTRA

@Suite("Pages of All capabilities")
@MainActor
struct CapabilityPagesStateTests {
    private typealias Fixture = CapabilityPagesFixture

    private let jira = "jira-workflow"
    private let origin = CapabilityPagesState.Origin(id: CapabilityPagesFixture.id(1), name: "Example reports")

    @Test("Each page knows the one before it")
    func parents() {
        #expect(CapabilityRoute.list.parent == nil)
        #expect(CapabilityRoute.capability(jira).parent == .list)
        #expect(CapabilityRoute.connection(Fixture.id(2), of: jira).parent == .capability(jira))
        #expect(CapabilityRoute.newConnection(of: jira).parent == .capability(jira))

        let state = CapabilityPagesState()
        state.open(.connection(Fixture.id(2), of: jira))
        #expect(state.goUp() && state.route == .capability(jira))
        #expect(state.goUp() && state.route == .list)
        #expect(!state.goUp() && state.route == .list)
    }

    @Test("The names in the header lead back, and the last one is the open page")
    func crumbs() {
        let connection = Fixture.id(2)
        func crumbs(_ route: CapabilityRoute) -> [AllCapabilitiesCrumb] {
            AllCapabilitiesCrumb.crumbs(
                for: route, capability: { $0 == jira ? "Jira" : nil }, connection: { $0 == connection ? "Team Jira" : nil }
            )
        }
        #expect(crumbs(.list).map(\.title) == ["All capabilities"])
        let path = crumbs(.connection(connection, of: jira))
        #expect(path.map(\.title) == ["All capabilities", "Jira", "Team Jira"])
        #expect(path.map(\.route) == [.list, .capability(jira), nil])
        #expect(crumbs(.newConnection(of: jira)).map(\.title) == ["All capabilities", "Jira", "New connection"])
        // One that is gone still has a way back.
        #expect(crumbs(.connection(Fixture.id(9), of: "gone")).map(\.title) == ["All capabilities", "Capability", "Connection"])
    }

    @Test("The way back to the workspace stays while the person moves, and a new visit has its own")
    func wayBack() {
        let state = CapabilityPagesState()
        state.open(.capability(jira), from: origin)
        state.text = "jira"
        state.show(.newConnection(of: jira))
        state.goUp()
        state.show(.list)
        #expect(state.origin == origin)
        #expect(state.text == "jira")

        state.open()
        #expect(state.origin == nil)
        #expect(state.text.isEmpty)
        #expect(state.route == .list)
    }

    @Test("A renamed workspace gives the way back its new name, and a deleted one takes it away")
    func renamedOrigin() {
        let state = CapabilityPagesState()
        state.open(.list, from: origin)
        state.refreshOrigin { _ in "Example site" }
        #expect(state.origin?.name == "Example site")
        state.refreshOrigin { _ in nil }
        #expect(state.origin == nil)
        state.refreshOrigin { _ in "Another" }
        #expect(state.origin == nil)
    }

    @Test("Every request starts the page again, also for the open one, and clears an old message")
    func visits() {
        let state = CapabilityPagesState()
        let visit = state.visit
        state.show(.capability(jira))
        state.failure = CapabilityFailure(message: "It did not work.")
        state.show(.capability(jira))
        #expect(state.visit == visit + 2)
        #expect(state.failure == nil)
    }

    @Test("The list shows the capability that was open, and gives the keyboard back only to a keyboard")
    func backToTheList() {
        let state = CapabilityPagesState()
        state.show(.capability(jira), fromKeyboard: true)
        state.show(.connection(Fixture.id(2), of: jira))
        #expect(state.returnedFrom == nil)
        state.show(.list)
        #expect(state.returnedFrom == jira)
        #expect(state.returnsToKeyboard)

        state.show(.capability("other"))
        state.goUp()
        #expect(state.returnedFrom == "other")
        #expect(!state.returnsToKeyboard)

        state.open()
        #expect(state.returnedFrom == nil)
    }

    @Test("A new connection is remembered until its page is there, and no longer")
    func newConnection() {
        let state = CapabilityPagesState()
        state.showNew(Fixture.id(3), of: jira)
        #expect(state.route == .connection(Fixture.id(3), of: jira))
        #expect(state.newConnection == Fixture.id(3))
        state.newArrived()
        #expect(state.newConnection == nil)

        state.showNew(Fixture.id(3), of: jira)
        state.show(.list)
        #expect(state.newConnection == nil)
    }

    @Test("The same for a new capability")
    func newCapability() {
        let state = CapabilityPagesState()
        #expect(!state.isWaitingForNew)
        state.showNewCapability(jira)
        #expect(state.route == .capability(jira) && state.isWaitingForNew)
        state.newArrived()
        #expect(!state.isWaitingForNew)

        state.showNewCapability(jira)
        state.open()
        #expect(!state.isWaitingForNew)
    }

    @Test("After an editor the open page starts again, and stays where it is")
    func afterAnEditor() {
        let state = CapabilityPagesState()
        state.open(.capability(jira), from: origin)
        state.failure = CapabilityFailure(message: "It did not work.")
        let visit = state.visit
        state.startPage()
        #expect(state.visit == visit + 1)
        #expect(state.route == .capability(jira) && state.origin == origin)
        #expect(state.failure != nil)
    }

    @Test("Only the page of what was removed closes")
    func leaving() {
        let state = CapabilityPagesState()
        let connection = CapabilityRoute.connection(Fixture.id(2), of: jira)
        state.show(connection)
        state.leave(.connection(Fixture.id(5), of: jira))
        #expect(state.route == connection)
        state.leave(connection)
        #expect(state.route == .capability(jira))
    }

    @Test("A row of a workspace is open for one visit")
    func openedRow() {
        let state = CapabilityPagesState()
        #expect(state.openedRow(at: 0) == nil)
        state.openRow(jira, at: 4)
        #expect(state.openedRow(at: 4) == jira)
        #expect(state.openedRow(at: 5) == nil)
        state.openRow(nil, at: 5)
        #expect(state.openedRow(at: 5) == nil)
        #expect(CapabilityRoute.connection(Fixture.id(2), of: jira).openedInWorkspace == Fixture.id(2).uuidString)
        #expect(CapabilityRoute.newConnection(of: jira).openedInWorkspace == jira)
        #expect(CapabilityRoute.list.openedInWorkspace == nil)
    }

    @Test("Today's editor opens for a workspace that knows the connection")
    func editorWorkspace() {
        func place(_ number: Int) -> CapabilityConnectionPlace { .init(id: Fixture.id(number), name: "Example \(number)") }
        let connection = Fixture.connection(1, onIn: [place(1)], offIn: [place(2)])
        func workspace(_ preferred: Int?, _ connection: CapabilityConnection) -> UUID? {
            CapabilityEditorRequest.workspace(for: connection, preferred: preferred.map(Fixture.id))
        }
        #expect(workspace(2, connection) == Fixture.id(2))
        #expect(workspace(7, connection) == Fixture.id(1))
        #expect(workspace(nil, connection) == Fixture.id(1))
        #expect(workspace(7, Fixture.connection(1)) == Fixture.id(7))
        // An archived one is the last choice.
        let old = CapabilityConnectionPlace(CapabilityPlace(id: Fixture.id(3), name: "Old site", isArchived: true))
        #expect(workspace(nil, Fixture.connection(1, onIn: [old], offIn: [place(2)])) == Fixture.id(2))
        #expect(workspace(nil, Fixture.connection(1, onIn: [old])) == Fixture.id(3))
    }

    @Test("Something new starts in a workspace that the menus have")
    func startWorkspace() {
        var actions = CapabilityPageActions()
        #expect(actions.startWorkspace(from: Fixture.id(1)) == nil)
        actions.workspaces = [1, 2, 3].map { CapabilityWorkspaceRef(id: Fixture.id($0), name: "Example \($0)") }
        actions.currentWorkspace = Fixture.id(2)
        #expect(actions.startWorkspace(from: Fixture.id(3)) == Fixture.id(3))
        #expect(actions.startWorkspace(from: nil) == Fixture.id(2))
        // The person came from an archived workspace, and it is on screen too.
        #expect(actions.startWorkspace(from: Fixture.id(9)) == Fixture.id(2))
        actions.currentWorkspace = Fixture.id(9)
        #expect(actions.startWorkspace(from: Fixture.id(9)) == Fixture.id(1))
    }

    @Test("A failure shows on the page for a button, and under the field for a field")
    func failures() {
        struct Failure: Error {}
        let state = CapabilityPagesState()
        let work = CapabilityPageWork(state: state)
        #expect(!work.onPage {})
        #expect(state.failure == nil)
        #expect(work.onPage { throw Failure() })
        #expect(state.failure != nil)
        #expect(!work.onPage {})
        #expect(state.failure == nil)
        #expect(work.inPlace { throw Failure() } != nil)
        #expect(state.failure == nil)
        #expect(work.inPlace {} == nil)
    }

    @Test("A change that may be saved shows on the page, also when a field made it")
    func maybeSaved() {
        let problem = PluginOperationProblem.savedRecoveryPending(UUID())
        let state = CapabilityPagesState()
        let work = CapabilityPageWork(state: state)
        #expect(work.onPage { throw problem })
        #expect(state.failure?.mayBeSaved == true)
        state.failure = nil
        let message = work.inPlace { throw problem }
        #expect(state.failure == CapabilityFailure(message: message ?? "", mayBeSaved: true))
    }

    @Test("What a closing page could not save survives the way to the next page, until somebody saw it")
    func lateFailure() {
        let state = CapabilityPagesState()
        state.failedLate("Another connection has this name.", of: "Name of Team Jira")
        #expect(state.lateFailure?.message == "Name of Team Jira was not saved. Another connection has this name.")
        state.open()
        #expect(state.lateFailure != nil)
        state.failureAppeared()
        #expect(state.failure != nil && state.lateFailure == nil)
        state.open()
        #expect(state.failure == nil)

        // The page of a workspace shows it too, so who comes from there saw it.
        state.failedLate("Another connection has this name.", of: "Name of Team Jira")
        state.open(.list, from: origin)
        #expect(state.failure == nil)
    }

    @Test("A late change that may be saved is not called lost")
    func lateAndMaybeSaved() {
        let state = CapabilityPagesState()
        let work = CapabilityPageWork(state: state)
        let message = work.inPlace { throw PluginOperationProblem.savedRecoveryPending(UUID()) } ?? ""
        state.failedLate(message, of: "Name of Team Jira")
        #expect(state.failure == CapabilityFailure(message: message, mayBeSaved: true, isLate: true))
    }
}
