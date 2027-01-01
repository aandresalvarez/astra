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
        #expect(CapabilityRoute.edit(jira).parent == .capability(jira))
        for route in [CapabilityRoute.new(startsWithServer: false), .new(startsWithServer: true), .file] {
            #expect(route.parent == .list && route.packageID == nil && route.openedInWorkspace == nil)
        }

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
                for: route, capability: { $0 == jira ? "Jira" : nil }, connection: { $0 == connection ? "Team Jira" : nil },
                file: "Meeting notes"
            )
        }
        #expect(crumbs(.list).map(\.title) == ["All capabilities"])
        let path = crumbs(.connection(connection, of: jira))
        #expect(path.map(\.title) == ["All capabilities", "Jira", "Team Jira"])
        #expect(path.map(\.route) == [.list, .capability(jira), nil])
        #expect(crumbs(.newConnection(of: jira)).map(\.title) == ["All capabilities", "Jira", "New connection"])
        #expect(crumbs(.new(startsWithServer: false)).map(\.title) == ["All capabilities", "New capability"])
        #expect(crumbs(.new(startsWithServer: true)).map(\.title) == ["All capabilities", "New capability"])
        #expect(crumbs(.edit(jira)).map(\.title) == ["All capabilities", "Jira", "Edit"])
        #expect(crumbs(.edit(jira)).map(\.route) == [.list, .capability(jira), nil])
        #expect(crumbs(.file).map(\.title) == ["All capabilities", "Meeting notes"])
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

    // MARK: What is typed, and a file

    private let new = CapabilityRoute.new(startsWithServer: false)
    private let newServer = CapabilityRoute.new(startsWithServer: true)

    @Test("The menu opens a page for the first two, and a panel for the others")
    func add() {
        let state = CapabilityPagesState()
        state.add(.create)
        #expect(state.route == new && state.addition == nil)
        state.add(.server)
        #expect(state.route == newServer && state.addition == nil)
        #expect(state.form(at: newServer).form.need == .server)
        #expect(state.form(at: new).form.need == .nothing)
        state.show(.list)
        for way in [AllCapabilitiesAddition.file, .source] {
            state.add(way)
            #expect(state.route == .list && state.addition == way)
        }
    }

    @Test("What is typed stays while the person looks at another page, and each page has its own")
    func keptForm() {
        let state = CapabilityPagesState()
        state.show(new)
        state.form(at: new).change { $0.name = "Delivery checks" }
        state.show(.capability(jira))
        state.open(.list, from: origin)
        state.show(new)
        #expect(state.form(at: new).form.name == "Delivery checks")
        #expect(state.form(at: newServer).form.name.isEmpty)
        #expect(state.form(at: .edit(jira), editing: Fixture.package(jira)).isEditing)
        #expect(state.form(at: .edit(jira)) !== state.form(at: .edit("other"), editing: Fixture.package("other")))
    }

    @Test("Cancel forgets what was typed, and goes to the page before")
    func canceledForm() {
        let state = CapabilityPagesState()
        state.show(new)
        state.form(at: new).change { $0.name = "Delivery checks" }
        state.cancelForm(at: new)
        #expect(state.route == .list)
        #expect(state.form(at: new).form.name.isEmpty)

        let edit = CapabilityRoute.edit(jira)
        state.show(edit)
        _ = state.form(at: edit, editing: Fixture.package(jira))
        state.cancelForm(at: edit)
        #expect(state.route == .capability(jira))
    }

    @Test("A saved one opens, says so once, and its form starts empty again")
    func savedForm() {
        let state = CapabilityPagesState()
        state.show(new)
        state.form(at: new).change { $0.name = "Delivery checks" }
        state.formSaved(at: new, as: "delivery-checks")
        #expect(state.route == .capability("delivery-checks") && state.newCapability == "delivery-checks")
        #expect(state.done == "Added. Now turn it on where tasks need it.")
        #expect(state.form(at: new).form.name.isEmpty)
        state.show(.list)
        #expect(state.done == nil)
    }

    @Test("A server that names a key says where the person enters it")
    func savedServerWithAKey() throws {
        let state = CapabilityPagesState()
        let json = #"{"mcpServers":{"notes":{"command":"npx","args":["-y","notes-mcp@1.0.0"],"env":{"NOTES_KEY":"example-value"}}}}"#
        let form = try CapabilityFormTests.serverForm(json)
        // A new text of the server drops the answer of the check, so it comes first.
        state.show(new)
        state.form(at: new).change { $0.server = json }
        state.form(at: new).change { $0 = form }
        state.formSaved(at: new, as: "notes")
        #expect(state.done == "Added. Turn it on where tasks need it, and then enter NOTES_KEY in “All settings…”.")

        // It is not about the server any more.
        state.show(new)
        state.form(at: new).change { $0.server = json }
        state.form(at: new).change { $0 = form; $0.need = .nothing }
        state.formSaved(at: new, as: "notes")
        #expect(state.done == "Added. Now turn it on where tasks need it.")
    }

    @Test("One with an account goes on to its first connection")
    func savedWithAnAccount() {
        let state = CapabilityPagesState()
        state.show(new)
        state.form(at: new).change { $0.need = .account }
        state.formSaved(at: new, as: "tracker")
        #expect(state.route == .newConnection(of: "tracker"))
        #expect(state.done == "Added. Now connect an account.")
    }

    @Test("A saved change goes back to its capability")
    func savedChange() {
        let state = CapabilityPagesState()
        let edit = CapabilityRoute.edit(jira)
        state.show(edit)
        _ = state.form(at: edit, editing: Fixture.package(jira))
        state.formSaved(at: edit, as: jira)
        #expect(state.route == .capability(jira) && !state.isWaitingForNew)
        #expect(state.done == "Saved. Tasks use it from their next message.")
    }

    @Test("Someone who went to another page while it was saved stays there")
    func savedElsewhere() {
        let state = CapabilityPagesState()
        state.show(new)
        state.form(at: new).change { $0.name = "Delivery checks" }
        state.show(.capability(jira))
        let visit = state.visit
        state.formSaved(at: new, as: "delivery-checks")
        #expect(state.route == .capability(jira) && state.visit == visit && state.done == nil)
        #expect(state.form(at: new).form.name.isEmpty)
    }

    private func file(replaces: Bool = false) -> CapabilityFilePreview {
        let update = CapabilityPackageValidationIssue(
            severity: .warning, code: .packageUpdate, title: "Update", message: "", component: nil
        )
        return CapabilityFilePreview(
            report: CapabilityPackageValidationReport(package: Fixture.package(), issues: replaces ? [update] : []),
            installed: [Fixture.package()]
        )
    }

    @Test("A file waits on its page until it is added or canceled")
    func fileReview() {
        let state = CapabilityPagesState()
        state.review(file())
        #expect(state.route == .file && state.file?.name == "Meeting notes")
        state.show(.capability(jira))
        #expect(state.file != nil)
        state.show(.file)
        state.cancelFile()
        #expect(state.route == .list && state.file == nil)

        state.review(file())
        state.fileAdded(as: "example-notes")
        #expect(state.route == .capability("example-notes") && state.file == nil)
        #expect(state.done == "Added. Now turn it on where tasks need it.")
        // The page of one that was here before says by itself what comes next.
        state.review(file(replaces: true))
        state.fileAdded(as: "example-notes")
        #expect(state.route == .capability("example-notes") && state.done == nil)
    }

    @Test("The page of a change is kept for its text only")
    func keptChange() {
        let state = CapabilityPagesState()
        let edit = CapabilityRoute.edit(jira)
        #expect(!state.holdsText(at: edit))
        let form = state.form(at: edit, editing: Fixture.package(jira))
        #expect(!state.holdsText(at: edit))
        form.change { $0.line = "Mine" }
        #expect(state.holdsText(at: edit))
        // It was removed: taking the word back does not close the page.
        form.follow(nil)
        form.change { $0.line = CapabilityForm(editing: Fixture.package(jira)).line }
        #expect(state.holdsText(at: edit))
        state.cancelForm(at: edit)
        #expect(!state.holdsText(at: edit))
    }

    @Test("What is typed for a connection waits behind another page, until it is saved or canceled")
    func keptConnection() {
        let state = CapabilityPagesState()
        var form = ConnectionForm(kind: Fixture.jira, workspace: Fixture.id(1))
        state.open(.newConnection(of: jira), from: origin)
        state.setConnectionForm(form, of: jira)
        #expect(state.unsavedConnections.isEmpty)
        form.name = "Team Jira"
        state.setConnectionForm(form, of: jira)
        // From everywhere it is the same one.
        state.show(.list)
        state.open(.newConnection(of: jira))
        #expect(state.connectionForm(of: jira) == form)
        #expect(state.connectionForm(of: "other") == nil)
        #expect(state.unsavedConnections == [form])

        state.cancelConnection(of: jira)
        #expect(state.connectionForm(of: jira) == nil)
        #expect(state.route == .capability(jira))

        state.setConnectionForm(form, of: jira)
        state.showNew(Fixture.id(3), of: jira)
        #expect(state.connectionForm(of: jira) == nil)

        // The capability was removed, and with it the only page of the form.
        state.setConnectionForm(form, of: jira)
        state.leave(.capability(jira))
        #expect(state.connectionForm(of: jira) == nil)
    }

    @Test("A form counts as unsaved with what is typed, and not with a choice")
    func unsavedForms() {
        let state = CapabilityPagesState()
        let new = CapabilityRoute.new(startsWithServer: false)
        let model = state.form(at: new)
        _ = state.form(at: .edit(jira), editing: Fixture.package(jira))
        model.change { $0.need = .program }
        #expect(state.unsavedForms.isEmpty)
        model.change { $0.program = "dbt" }
        #expect(state.unsavedForms.map { $0.route } == [new])

        var connection = ConnectionForm(kind: Fixture.jira)
        connection.name = "Team Jira"
        state.setConnectionForm(connection, of: jira)
        state.discardUnsavedText()
        #expect(state.unsavedForms.isEmpty && state.unsavedConnections.isEmpty)
        #expect(state.form(at: new).form == CapabilityForm())
    }

    @Test("A file is read again before it is added, and only what the person read is added")
    func addsWhatWasRead() async {
        struct Failure: Error {}
        let state = CapabilityPagesState()
        let work = CapabilityPageWork(state: state)
        let first = file()
        state.review(first)
        var added: [UUID] = []
        let again = file()
        await work.onFile(first, read: { #expect(state.addedFile == first.id); return again }) { added.append($0.id) }
        #expect(added == [again.id] && state.addedFile == nil && state.failure == nil)

        // It replaces another one now, so the person reads that first.
        let changed = file(replaces: true)
        let visit = state.visit
        await work.onFile(first, read: { changed }) { added.append($0.id) }
        #expect(added == [again.id])
        #expect(state.route == .file && state.file?.id == changed.id && state.visit == visit + 1)
        #expect(state.failure?.message == CapabilityFileWords.changed)
        await work.onFile(changed, read: { changed }) { _ in throw Failure() }
        #expect(state.failure != nil && state.file?.id == changed.id && state.addedFile == nil)
    }

    @Test("A file that was canceled, or is being added already, is not added")
    func addsOnce() async {
        let state = CapabilityPagesState()
        let work = CapabilityPageWork(state: state)
        let first = file()
        state.review(first)
        await work.onFile(first, read: {
            #expect(!state.startAdding(first))
            state.cancelFile()
            return first
        }) { _ in Issue.record("It was added.") }
        await work.onFile(first, read: { Issue.record("It was read."); return first }) { _ in }

        // Someone who left the page meanwhile reads there what happened.
        state.review(first)
        await work.onFile(first, read: {
            state.show(.list)
            return self.file(replaces: true)
        }) { _ in Issue.record("It was added.") }
        #expect(state.route == .list && state.file == nil)
        #expect(state.lateFailure?.message == CapabilityFileWords.notAdded("Meeting notes"))
    }

    @Test("A form that fails says why, and on another page also which one")
    func formFailures() async {
        struct Failure: LocalizedError { var errorDescription: String? { "The disk is full." } }
        let state = CapabilityPagesState()
        let work = CapabilityPageWork(state: state)
        var form = CapabilityForm()
        form.name = "Delivery checks"
        state.show(new)
        await work.onForm(form, at: new) { throw Failure() }
        let here = state.failure?.message
        #expect(here?.contains("The disk is full.") == true && here?.contains("Delivery checks") == false)
        state.show(.list)
        await work.onForm(form, at: new) { throw Failure() }
        #expect(state.lateFailure?.message.hasPrefix("Delivery checks was not added.") == true)
        await work.onForm(form, at: new) {}
        #expect(state.failure == nil)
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

    @Test("The editor of a connection opens for a workspace that knows the connection")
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
