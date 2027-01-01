import Foundation
import Testing
@testable import ASTRA

@Suite("Fields of a connection")
@MainActor
struct CapabilityFieldTests {
    private typealias Fixture = CapabilityPagesFixture

    // MARK: A field that saves on purpose

    @Test("It saves a changed text once, without the spaces around it")
    func saving() {
        var saved: [String] = []
        var draft = CapabilityFieldDraft("Team Jira")
        draft.commit(isRequired: true) { saved.append($0); return nil }
        #expect(saved.isEmpty)
        draft.text = "  Support Jira "
        #expect(draft.isChanged)
        #expect(saved.isEmpty)
        draft.commit(isRequired: true) { saved.append($0); return nil }
        draft.commit(isRequired: true) { saved.append($0); return nil }
        #expect(saved == ["Support Jira"])
        #expect(draft.text == "Support Jira" && !draft.isChanged)
    }

    @Test("A refused text stays, with the reason, until the person types or takes it back")
    func refused() {
        var draft = CapabilityFieldDraft("Team Jira")
        draft.text = "Taken"
        draft.commit(isRequired: true) { _ in "Another connection has this name." }
        #expect(draft.text == "Taken")
        #expect(draft.error == "Another connection has this name.")
        draft.text = "Taken 2"
        #expect(draft.error == nil)
        draft.restore()
        #expect(draft.text == "Team Jira" && draft.error == nil)
    }

    @Test("An empty text is not saved where one is needed, and is where it is not")
    func empty() {
        var saved: [String] = []
        var required = CapabilityFieldDraft("Team Jira")
        required.text = "  "
        required.commit(isRequired: true) { saved.append($0); return nil }
        #expect(saved.isEmpty)
        #expect(required.error == CapabilityFieldDraft.requiredMessage)
        var optional = CapabilityFieldDraft("ENG")
        optional.text = ""
        optional.commit(isRequired: false) { saved.append($0); return nil }
        #expect(saved == [""])
        #expect(optional.error == nil)
    }

    @Test("A value that changes somewhere else does not take what the person is typing")
    func receiving() {
        var idle = CapabilityFieldDraft("Team Jira")
        idle.receive("Support Jira")
        #expect(idle.text == "Support Jira")
        var typing = CapabilityFieldDraft("Team Jira")
        typing.text = "Team A"
        typing.receive("Support Jira")
        #expect(typing.text == "Team A")
        typing.restore()
        #expect(typing.text == "Support Jira")
    }

    // MARK: A new connection

    private func filledForm() -> ConnectionForm {
        var form = ConnectionForm(kind: Fixture.jira, workspace: Fixture.id(1))
        form.name = " Team Jira "
        form[Fixture.addressField] = "team.atlassian.net/browse/ENG-1"
        form[Fixture.emailField] = "team@example.org"
        return form
    }

    private func filledKeys() -> ConnectionKeys {
        var keys = ConnectionKeys()
        keys[Fixture.tokenField] = " not-a-real-token "
        return keys
    }

    @Test("It is complete with a name, a workspace and what the service needs")
    func complete() {
        #expect(filledForm().isComplete(with: filledKeys()))
        let gaps: [(String, (inout ConnectionForm) -> Void)] = [
            ("name", { $0.name = "  " }),
            ("workspace", { $0.workspace = nil }),
            ("address", { $0[Fixture.addressField] = "" }),
            ("email", { $0[Fixture.emailField] = " " })
        ]
        for (name, remove) in gaps {
            var form = filledForm()
            remove(&form)
            #expect(!form.isComplete(with: filledKeys()), "\(name)")
        }
        var keys = filledKeys()
        keys[Fixture.tokenField] = " "
        #expect(!filledForm().isComplete(with: keys))
        #expect(!filledForm().isComplete(with: ConnectionKeys()))
        #expect(!ConnectionForm(kind: nil, workspace: Fixture.id(1)).isComplete(with: filledKeys()))
    }

    @Test("What is saved has no spaces around it, and nothing that was left empty")
    func draft() {
        var form = filledForm()
        form[Fixture.projectsField] = "  "
        let draft = form.draft(with: filledKeys())
        #expect(draft.name == "Team Jira")
        #expect(draft.address == "https://team.atlassian.net")
        #expect(draft.values == ["JIRA_EMAIL": "team@example.org", "JIRA_API_TOKEN": "not-a-real-token"])
    }

    @Test("The form takes no key, and neither it nor the keys print what is in them")
    func keys() {
        var form = filledForm(), keys = filledKeys()
        form[Fixture.tokenField] = "not-a-real-token"
        #expect(form == filledForm())
        #expect(form[Fixture.tokenField].isEmpty)
        #expect(form.draft(with: ConnectionKeys()).values == ["JIRA_EMAIL": "team@example.org"])
        for text in ["\(form)", String(reflecting: form), "\(keys)", String(reflecting: keys)] {
            #expect(!text.contains("not-a-real-token") && !text.contains("team@example.org"))
        }
        keys.clear()
        #expect(keys == ConnectionKeys())
    }

    @Test("A choice alone is no work of the person, and anything typed is")
    func unsavedConnection() {
        let other = CapabilityConnectionKind(
            id: "other", name: "Other", fields: [Fixture.addressField], defaultAddress: "https://service.example.org/api/"
        )
        var form = ConnectionForm(kind: Fixture.jira, workspace: Fixture.id(1))
        #expect(!form.isUnsaved)
        form.choose(other)
        form.workspace = Fixture.id(2)
        #expect(!form.isUnsaved)
        form[Fixture.addressField] = "https://other.example.org"
        #expect(form.isUnsaved)
        form.choose(Fixture.jira)
        #expect(!form.isUnsaved)
        form[Fixture.emailField] = "team@example.org"
        #expect(form.isUnsaved)
    }

    @Test("A form that opens again fits the services and the workspaces that are there now")
    func openedAgain() {
        let here = Fixture.id(1), there = Fixture.id(2)
        func opened(
            _ form: ConnectionForm, kinds: [CapabilityConnectionKind] = [Fixture.jira], workspaces: [UUID]? = nil, asks: Bool = true
        ) -> ConnectionForm {
            form.opened(kinds: kinds, workspaces: workspaces ?? [here, there], start: there, asksForWorkspace: asks)
        }
        #expect(opened(ConnectionForm()) == ConnectionForm(kind: Fixture.jira, workspace: there))
        #expect(opened(filledForm()) == filledForm())
        // From a workspace, the connection is for that one.
        #expect(opened(filledForm(), asks: false).workspace == there)
        #expect(opened(filledForm(), asks: false).name == " Team Jira ")
        #expect(opened(filledForm(), workspaces: [there]).workspace == there)

        let changed = opened(filledForm(), kinds: [Fixture.cloud])
        #expect(changed.kind == Fixture.cloud && changed.name == " Team Jira ")
        #expect(changed[Fixture.emailField].isEmpty)
    }

    @Test("Another service starts with empty fields and its own address")
    func anotherService() {
        let other = CapabilityConnectionKind(
            id: "other", name: "Other", fields: [Fixture.addressField, Fixture.tokenField],
            defaultAddress: "https://service.example.org/api/"
        )
        var form = filledForm()
        form.choose(other)
        #expect(form[Fixture.emailField].isEmpty)
        #expect(form[Fixture.addressField] == "https://service.example.org/api/")
        #expect(form.name == " Team Jira ")
    }

    // MARK: Address

    @Test("An address gets its scheme, and only a site of Atlassian loses its page")
    func addresses() {
        let cases = [
            ("team.atlassian.net", "https://team.atlassian.net"),
            (" https://team.atlassian.net/jira/software/projects/ENG ", "https://team.atlassian.net"),
            ("jira.example.org/path", "https://jira.example.org/path"),
            ("http://localhost:8080/api/", "http://localhost:8080/api/"),
            ("https://atlassian.net.example.org/x", "https://atlassian.net.example.org/x"),
            ("", "")
        ]
        for (typed, saved) in cases { #expect(ConnectionAddress.complete(typed) == saved, "\(typed)") }
        #expect(ConnectionAddress.shown("https://team-jira.example.org/") == "team-jira.example.org")
        #expect(ConnectionAddress.shown("HTTP://example.org/api/") == "example.org/api")
        #expect(ConnectionAddress.shown("") == "")
    }

    // MARK: The page of a connection

    @Test("It checks until the answer to the last question is there")
    func checking() async {
        var waiting: [CheckedContinuation<Void, Never>] = []
        var actions = CapabilityPageActions()
        actions.check = { _ in await withCheckedContinuation { waiting.append($0) } }
        let model = ConnectionPageModel()
        func turns(until done: () -> Bool) async {
            for _ in 0..<1_000 where !done() { await Task.yield() }
        }
        model.startCheck(Fixture.id(1), actions)
        model.startCheck(Fixture.id(1), actions)
        await turns { waiting.count == 2 }
        #expect(waiting.count == 2 && model.isChecking)
        waiting[0].resume()
        for _ in 0..<20 { await Task.yield() }
        #expect(model.isChecking)
        waiting[1].resume()
        await turns { !model.isChecking }
        #expect(!model.isChecking)
    }

    @Test("A removed connection saves nothing more; one that could not be removed still does")
    func removal() {
        let state = CapabilityPagesState()
        let removal = CapabilityRemoval(
            name: "Team Jira",
            scope: .connection(PluginAccountDeletionScope(accountID: Fixture.id(1), workspaces: []), of: "jira-workflow")
        )
        var actions = CapabilityPageActions()
        actions.remove = { _ in state.failure = CapabilityFailure(message: "It did not work.") }
        let model = ConnectionPageModel()
        model.removal = removal
        model.remove(removal, state: state, actions)
        #expect(!model.isRemoved)
        #expect(model.removal == nil)

        actions.remove = { _ in state.failure = nil }
        model.remove(removal, state: state, actions)
        #expect(model.isRemoved)
    }
}
