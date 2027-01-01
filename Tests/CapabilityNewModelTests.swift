import Foundation
import Testing
import ASTRACore
@testable import ASTRA

@Suite("Form of a new capability")
@MainActor
struct CapabilityNewModelTests {
    /// Answers when the test says so, and in the order it wants.
    private actor Answers<Value: Sendable> {
        private(set) var asked: [String] = []
        private var waiting: [CheckedContinuation<Value, Never>] = []

        func answer(to question: String) async -> Value {
            asked.append(question)
            return await withCheckedContinuation { waiting.append($0) }
        }

        func give(_ value: Value, to number: Int) { waiting[number].resume(returning: value) }
    }

    /// Counts turns, not seconds.
    private func settle(until done: () async -> Bool) async throws {
        for _ in 0..<2_000 {
            if await done() { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("It did not happen.")
    }

    /// Enough turns for an answer that must change nothing.
    private func letItArrive() async throws {
        for _ in 0..<20 { try await Task.sleep(for: .milliseconds(1)) }
    }

    private func finding(_ input: String, name: String? = "Papers", line: String? = "Search papers") -> MCPServerFinding {
        MCPServerFinding(
            input: input, server: PluginMCPServer(id: "papers", displayName: "papers", transport: .stdio, command: "npx"),
            name: name, line: line, tools: ["Search", "Read"]
        )
    }

    private func form(server: String = "", _ edit: (inout CapabilityForm) -> Void = { _ in }) -> CapabilityForm {
        var form = CapabilityForm(startsWithServer: !server.isEmpty)
        form.server = server
        edit(&form)
        return form
    }

    // MARK: The server

    @Test("A server fills the empty name and line")
    func serverFillsWhatIsEmpty() async throws {
        let found = finding("npx papers")
        let model = CapabilityNewModel(form(server: "npx papers"), tools: CapabilityNewTools(checkServer: { _ in .works(found) }))
        model.checkServer()
        #expect(model.serverCheck == .running)
        try await settle { model.serverCheck != .running }
        #expect(model.serverCheck == .works(found))
        #expect(model.form.name == "Papers" && model.form.line == "Search papers")
        #expect(model.form.checkedServer == found)
    }

    @Test("What the person wrote stays, also while the server starts")
    func serverKeepsWhatIsWritten() async throws {
        let answers = Answers<MCPServerCheckResult>()
        let model = CapabilityNewModel(
            form(server: "npx papers"), tools: CapabilityNewTools(checkServer: { await answers.answer(to: $0) })
        )
        model.checkServer()
        try await settle { await answers.asked.count == 1 }
        model.change { $0.name = "My papers" }
        await answers.give(.works(finding("npx papers")), to: 0)
        try await settle { model.serverCheck != .running }
        #expect(model.form.name == "My papers" && model.form.line == "Search papers")
    }

    @Test("Another text drops the answer, also one that is on its way")
    func lateServerAnswer() async throws {
        let answers = Answers<MCPServerCheckResult>()
        let model = CapabilityNewModel(
            form(server: "npx papers"), tools: CapabilityNewTools(checkServer: { await answers.answer(to: $0) })
        )
        model.checkServer()
        try await settle { await answers.asked.count == 1 }
        model.change { $0.server = "npx other" }
        #expect(model.serverCheck == .none)
        model.checkServer()
        try await settle { await answers.asked.count == 2 }
        let other = finding("npx other", name: "Other")
        await answers.give(.works(other), to: 1)
        try await settle { model.serverCheck == .works(other) }
        await answers.give(.works(finding("npx papers")), to: 0)
        try await letItArrive()
        #expect(model.serverCheck == .works(other) && model.form.name == "Other")

        model.change { $0.server = "npx third" }
        #expect(model.serverCheck == .none && model.form.checkedServer == nil)
    }

    @Test("Stop ends it, and so does another answer to what it needs")
    func stoppedServer() async throws {
        let answers = Answers<MCPServerCheckResult>()
        let model = CapabilityNewModel(
            form { $0.need = .server; $0.server = "npx papers" },
            tools: CapabilityNewTools(checkServer: { await answers.answer(to: $0) })
        )
        model.checkServer()
        try await settle { await answers.asked.count == 1 }
        model.stopChecking()
        #expect(model.serverCheck == .none)
        await answers.give(.works(finding("npx papers")), to: 0)
        try await letItArrive()
        #expect(model.serverCheck == .none && model.form.checkedServer == nil)

        model.checkServer()
        model.change { $0.need = .nothing }
        #expect(model.serverCheck == .none)
        try await settle { await answers.asked.count == 2 }
        await answers.give(.failed(""), to: 1)
    }

    @Test("A server that asks for a sign-in works, and one that fails says why")
    func otherServerAnswers() async throws {
        let server = finding("npx papers").server
        let tools = CapabilityNewTools(checkServer: { $0 == "npx closed" ? .needsSignIn(server, lastWords: "No key") : .failed("It stopped at once.") })
        let model = CapabilityNewModel(form(server: "npx closed"), tools: tools)
        model.checkServer()
        try await settle { model.serverCheck != .running }
        #expect(model.serverCheck == .asksForSignIn(lastWords: "No key") && model.form.checkedServer?.server == server)
        model.change { $0.server = "npx broken" }
        model.checkServer()
        try await settle { model.serverCheck != .running }
        #expect(model.serverCheck == .failed("It stopped at once.") && model.form.checkedServer == nil)
    }

    @Test("Nothing is asked about an empty field")
    func emptyServer() {
        let model = CapabilityNewModel(form(server: "   "))
        model.checkServer()
        #expect(model.serverCheck == .none)
    }

    // MARK: The program

    @Test("An old answer about a program never replaces a newer one")
    func lateProgram() async throws {
        let answers = Answers<String?>()
        let model = CapabilityNewModel(form(), tools: CapabilityNewTools(findProgram: { await answers.answer(to: $0) }))
        model.change { $0.need = .program; $0.program = "db" }
        try await settle { await answers.asked == ["db"] }
        model.change { $0.program = " dbt " }
        try await settle { await answers.asked == ["db", "dbt"] }
        await answers.give("/opt/example/bin/dbt", to: 1)
        try await settle { model.program == .found("/opt/example/bin/dbt") }
        await answers.give(nil, to: 0)
        try await letItArrive()
        #expect(model.program == .found("/opt/example/bin/dbt"))
        model.change { $0.program = "" }
        #expect(model.program == .unknown)
    }

    @Test("A program that this Mac does not have")
    func missingProgram() async throws {
        let model = CapabilityNewModel(form())
        model.change { $0.program = "dbt" }
        try await settle { model.program == .missing }
    }

    // MARK: A first text

    private func writer(_ answers: Answers<String>) -> CapabilityNewTools {
        CapabilityNewTools(findWriter: { { form in await answers.answer(to: form.line) } })
    }

    @Test("A first text is offered only with an agent, with a line, and without a text")
    func offer() async {
        let model = CapabilityNewModel(form(), tools: writer(Answers()))
        model.change { $0.line = "Check the files" }
        #expect(!model.offersDraft)
        await model.findWriter()
        #expect(model.offersDraft)
        model.change { $0.line = "  " }
        #expect(!model.offersDraft)
        model.change { $0.line = "Check the files"; $0.instructions = "Count them." }
        #expect(!model.offersDraft)

        let alone = CapabilityNewModel(form { $0.line = "Check the files" })
        await alone.findWriter()
        #expect(!alone.offersDraft)
    }

    @Test("The first text goes into an empty field, and a later one never replaces what is typed")
    func draft() async throws {
        let answers = Answers<String>()
        let model = CapabilityNewModel(form { $0.line = "Check the files" }, tools: writer(answers))
        await model.findWriter()
        model.writeDraft()
        #expect(model.isWriting && !model.offersDraft)
        try await settle { await answers.asked == ["Check the files"] }
        // Typing stops it.
        model.change { $0.instructions = "My own words." }
        #expect(!model.isWriting)
        await answers.give("Late.", to: 0)
        try await letItArrive()
        #expect(model.form.instructions == "My own words." && model.firstDraft == nil)

        model.change { $0.instructions = "" }
        model.writeDraft()
        try await settle { await answers.asked.count == 2 }
        await answers.give("Count the files.", to: 1)
        try await settle { !model.isWriting }
        #expect(model.form.instructions == "Count the files." && model.firstDraft == "Count the files.")
    }

    @Test("A first text about an older name, line, need or program does not arrive", arguments: ["name", "line", "need", "program"])
    func draftOfAnOlderForm(field: String) async throws {
        let answers = Answers<String>()
        let model = CapabilityNewModel(form { $0.line = "Check the files" }, tools: writer(answers))
        await model.findWriter()
        model.writeDraft()
        try await settle { await answers.asked.count == 1 }
        // The server is no part of what the agent is asked.
        model.change { $0.server = "https://example.org/mcp" }
        #expect(model.isWriting)
        model.change {
            switch field {
            case "name": $0.name = "Another name"
            case "line": $0.line = "Send the files"
            case "need": $0.need = .account
            default: $0.program = "jq"
            }
        }
        #expect(!model.isWriting && model.offersDraft)
        await answers.give("About the old form.", to: 0)
        try await letItArrive()
        #expect(model.form.instructions.isEmpty && model.firstDraft == nil)
    }

    @Test("A second click stops it")
    func stoppedDraft() async throws {
        let answers = Answers<String>()
        let model = CapabilityNewModel(form { $0.line = "Check the files" }, tools: writer(answers))
        await model.findWriter()
        model.writeDraft()
        try await settle { await answers.asked.count == 1 }
        model.stopWriting()
        await answers.give("Late.", to: 0)
        try await letItArrive()
        #expect(model.form.instructions.isEmpty && model.offersDraft && model.writingError == nil)
    }

    @Test("A first text that fails says why, until the person types")
    func failedDraft() async throws {
        struct Failure: LocalizedError { var errorDescription: String? { "The agent is not signed in." } }
        let model = CapabilityNewModel(
            form { $0.line = "Check the files" }, tools: CapabilityNewTools(findWriter: { { _ in throw Failure() } })
        )
        await model.findWriter()
        model.writeDraft()
        try await settle { !model.isWriting }
        #expect(model.writingError == "The agent is not signed in." && model.offersDraft)
        model.change { $0.instructions = "Count them." }
        #expect(model.writingError == nil)
    }

    // MARK: Saving

    private var complete: CapabilityForm {
        form { $0.name = "Delivery checks"; $0.line = "Check the files"; $0.instructions = "Count them." }
    }

    @Test("A second click saves nothing twice, and what failed stays as it was typed")
    func savesOnce() async throws {
        let answers = Answers<String?>()
        let model = CapabilityNewModel(complete)
        var saved: [String] = []
        func save() { model.save(with: { await answers.answer(to: $0.name) }, then: { saved.append($0) }) }
        #expect(model.canSave)
        save()
        save()
        #expect(model.isSaving && !model.canSave)
        try await settle { await answers.asked.count == 1 }
        await answers.give(nil, to: 0)
        try await settle { !model.isSaving }
        #expect(saved.isEmpty && model.form == complete && model.canSave)

        save()
        try await settle { await answers.asked.count == 2 }
        await answers.give("delivery-checks", to: 1)
        try await settle { !model.isSaving }
        #expect(saved == ["delivery-checks"])
        #expect(await answers.asked == ["Delivery checks", "Delivery checks"])
    }

    @Test("A form with something missing is not saved")
    func incomplete() {
        let model = CapabilityNewModel(form())
        model.save(with: { _ in Issue.record("It was saved."); return nil }, then: { _ in })
        #expect(!model.canSave && !model.isSaving)
    }

    // MARK: A change

    @Test("A change follows a newer version of its capability, and keeps what the person wrote")
    func follows() {
        let first = CapabilityPagesFixture.package()
        let model = CapabilityNewModel(CapabilityForm(editing: first))
        #expect(!model.canSave)
        model.change { $0.line = "My own line" }
        var next = first
        next.version = "2.2"
        next.name = "Another name"
        model.follow(next)
        #expect(model.form.editing == next)
        #expect(model.form.line == "My own line")
        #expect(model.form.name == "Another name")
        #expect(model.conflict == nil)
    }

    private func edited(_ version: String, line: String) -> PluginPackage {
        var package = CapabilityPagesFixture.package()
        package.version = version
        package.description = line
        return package
    }

    @Test("The same field changed on both sides: the text stays on the version it was written on")
    func conflict() async throws {
        let first = edited("1.0.0", line: "First")
        let model = CapabilityNewModel(CapabilityForm(editing: first))
        model.change { $0.line = "Mine"; $0.instructions = "Count them." }
        let theirs = edited("1.0.1", line: "Theirs")
        model.follow(theirs)
        #expect(model.conflict == .changed)
        #expect(model.form.editing == first && model.form.line == "Mine" && model.form.instructions == "Count them.")
        #expect(model.form.isOutdated(by: [theirs]))

        // A save that was refused looks again, and a second one is refused too.
        for _ in 0..<2 {
            var refused = false
            model.save(with: { refused = $0.isOutdated(by: [theirs]); return nil }, then: { _ in Issue.record("It was saved.") })
            try await settle { !model.isSaving }
            model.follow(theirs)
            #expect(refused && model.conflict == .changed && model.form.editing == first && model.form.line == "Mine")
        }
        // The other window took its change back.
        model.follow(first)
        #expect(model.conflict == nil)
    }

    @Test("The same words on both sides are no conflict")
    func sameWords() {
        let model = CapabilityNewModel(CapabilityForm(editing: edited("1.0.0", line: "First")))
        model.change { $0.line = "Better " }
        let theirs = edited("1.0.1", line: "Better")
        model.follow(theirs)
        #expect(model.conflict == nil && model.form.editing == theirs && !model.isChanged)
    }

    @Test("A text over one that was removed stays, and is not outdated by something that is not there")
    func removed() {
        let first = edited("1.0.0", line: "First")
        let model = CapabilityNewModel(CapabilityForm(editing: first))
        model.follow(nil)
        #expect(model.conflict == nil, "nothing was typed, so there is nothing to keep")
        model.change { $0.line = "Mine" }
        model.follow(nil)
        #expect(model.conflict == .removed && model.form.line == "Mine" && model.isChanged)
        #expect(!model.form.isOutdated(by: []))
    }

    @Test("One that was added again with the same version is another one")
    func sameVersion() {
        let form = CapabilityForm(editing: edited("1.0.0", line: "First"))
        #expect(!form.isOutdated(by: [edited("1.0.0", line: "First")]))
        #expect(form.isOutdated(by: [edited("1.0.0", line: "Another")]))
        #expect(!CapabilityForm().isOutdated(by: [edited("1.0.0", line: "First")]))
    }
}

@Suite("Words of a new capability")
struct CapabilityNewWordsTests {
    @Test("The tools of a server fit in one sentence")
    func tools() {
        func names(_ count: Int) -> [String] { (0..<count).map { "T\($0 + 1)" } }
        #expect(CapabilityNewWords.works(tools: []) == "It works, and it has no tools.")
        #expect(CapabilityNewWords.notKept(["NOTES_KEY"]).hasPrefix("ASTRA does not keep what this text gives for NOTES_KEY. "))
        #expect(CapabilityNewWords.notKept(names(4)).contains(" T1, T2, T3, and T4. "))
        #expect(CapabilityNewWords.notKept(names(9)).contains(" T1, T2, T3, and 6 more. "))
        #expect(CapabilityNewWords.works(tools: ["Search"]) == "It works, and it has 1 tool: Search.")
        #expect(CapabilityNewWords.works(tools: names(4)) == "It works, and it has 4 tools: T1, T2, T3, T4.")
        // "And 1 more" would take the place of its name.
        #expect(CapabilityNewWords.works(tools: names(7)) == "It works, and it has 7 tools: T1, T2, T3, T4, T5, T6, T7.")
        #expect(
            CapabilityNewWords.works(tools: names(18)) == "It works, and it has 18 tools: T1, T2, T3, T4, T5, T6 and 12 more."
        )
    }

    @Test("Only a command runs on this Mac")
    func commands() {
        #expect(CapabilityNewWords.runsCommand("npx paper-server"))
        #expect(CapabilityNewWords.runsCommand("/opt/example/bin/paper-server --quiet"))
        for text in ["", "  ", "h", "https:/", "https://papers.example.org/mcp"] {
            #expect(!CapabilityNewWords.runsCommand(text), "\(text)")
        }
    }

    @Test("The button says what comes after it")
    func button() {
        var form = CapabilityForm()
        #expect(CapabilityNewWords.saveTitle(form) == "Add capability")
        form.need = .account
        #expect(CapabilityNewWords.saveTitle(form) == "Add, and connect an account")
        #expect(CapabilityNewWords.saveTitle(CapabilityForm(editing: CapabilityPagesFixture.package())) == "Save")
    }
}
