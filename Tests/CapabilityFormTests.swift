import Foundation
import Testing
import ASTRACore
@testable import ASTRA

@Suite("The form of a new capability")
struct CapabilityFormTests {
    static func form(
        _ name: String = "Meeting notes", need: CapabilityFormNeed = .nothing, line: String = "Finds what a team decided",
        instructions: String = "Look in the notes of the team first."
    ) -> CapabilityForm {
        var form = CapabilityForm(startsWithServer: need == .server)
        form.name = name
        form.line = line
        form.instructions = instructions
        form.need = need
        return form
    }

    /// With a server that was checked, and answered.
    static func serverForm(
        _ input: String = "npx -y @example/notes-mcp@1.2.0", instructions: String = "", needsSignIn: Bool = false
    ) throws -> CapabilityForm {
        var form = form(need: .server, instructions: instructions)
        form.server = input
        let server = try MCPServerReading.server(from: input)
        let finding = MCPServerFinding(input: input, server: server, name: "Notes", line: nil, tools: ["Search"])
        form.take(needsSignIn ? .needsSignIn(server, lastWords: nil) : .works(finding), for: input)
        return form
    }

    private func blockers(_ package: PluginPackage, installed: [PluginPackage] = []) -> [String] {
        CapabilityPackageValidator.validate(package: package, installedPackages: installed, checkPrerequisites: false)
            .blockers.map(\.message)
    }

    // MARK: - What it makes

    @Test("One that needs nothing else is a skill with the person's text")
    func nothing() throws {
        let package = try Self.form().package(installed: [])
        #expect(blockers(package) == [])
        #expect(package.id == "local.meeting-notes" && package.name == "Meeting notes")
        #expect(package.description == "Finds what a team decided")
        #expect(package.skills.map(\.behaviorInstructions) == ["Look in the notes of the team first."])
        #expect(package.connectors.isEmpty && package.localTools.isEmpty && package.mcpServers.isEmpty)
        #expect(package.governance.approvalStatus == .draft)
    }

    @Test("A program becomes a tool that is looked for, and the text names it")
    func program() throws {
        var form = Self.form(need: .program)
        form.program = "notes-cli --plain"
        let package = try form.package(installed: [])
        #expect(blockers(package) == [])
        let tool = try #require(package.localTools.first)
        #expect(tool.command == "notes-cli" && tool.arguments == "--plain")
        #expect(package.prerequisites.map(\.binary) == ["notes-cli"])
        let text = try #require(package.skills.first?.behaviorInstructions)
        #expect(text.hasPrefix("Look in the notes of the team first.") && text.contains("`notes-cli`"))
    }

    @Test("A text that already names the program stays as it is")
    func programInText() throws {
        var form = Self.form(need: .program, instructions: "Ask notes-cli for the last meeting.")
        form.program = "notes-cli"
        #expect(try form.package(installed: []).skills.first?.behaviorInstructions == "Ask notes-cli for the last meeting.")
        form.program = "notes"
        #expect(try form.package(installed: []).skills.first?.behaviorInstructions == "Ask notes-cli for the last meeting.")
        form.program = "note"
        #expect(try form.package(installed: []).skills.first?.behaviorInstructions.contains("`note`") == true)
    }

    @Test("A program can stand alone, without a text of the person")
    func programWithoutText() throws {
        var form = Self.form(need: .program, instructions: "")
        form.program = "notes-cli"
        #expect(form.canSave)
        let package = try form.package(installed: [])
        #expect(blockers(package) == [])
        #expect(package.skills.first?.behaviorInstructions == "Use the program `notes-cli` for this.")
    }

    @Test("What is no program is refused with a sentence", arguments: ["./notes-cli", "tools/notes", "notes; rm", "notes | sort", "/usr/bin/"])
    func notAProgram(_ program: String) {
        var form = Self.form(need: .program)
        form.program = program
        #expect(throws: CapabilityFormError.programNotUsable(program)) { try form.package(installed: []) }
    }

    /// Every word behind the first would be saved as an argument, and the first
    /// half of the path as the program.
    @Test("A path with a space is not cut in two")
    func pathWithSpace() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("astra form \(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let program = folder.appendingPathComponent("notes-cli").path
        try Data("#!/bin/sh\n".utf8).write(to: URL(fileURLWithPath: program))
        func problem(_ written: String) -> CapabilityFormError? {
            var form = Self.form(need: .program)
            form.program = written
            do {
                _ = try form.package(installed: [])
                return nil
            } catch { return error as? CapabilityFormError }
        }
        #expect(problem(program) == .programPathHasSpace && problem(program + " --plain") == .programPathHasSpace)
        #expect(problem("/example/nobody has/notes-cli") == .programNotThere("/example/nobody"))
        // These are whole: a program with its arguments.
        #expect(problem("/bin/ls -l") == nil && problem("notes-cli --plain") == nil && problem("/example/notes-cli") == nil)
    }

    @Test("A key behind the program is not saved")
    func keyBehindProgram() throws {
        var form = Self.form(need: .program)
        form.program = "notes-cli --token example-value"
        #expect(throws: CapabilityFormError.keyBehindProgram) { try form.package(installed: []) }
        #expect(CapabilityFormError.keyBehindProgram.errorDescription?.contains("example-value") == false)
    }

    @Test("The pages of a connection ask for what an account needs", arguments: CapabilitySignInKind.allCases)
    func account(_ signIn: CapabilitySignInKind) throws {
        var form = Self.form(need: .account)
        form.signIn = signIn
        let package = try form.package(installed: [])
        #expect(blockers(package) == [])
        let connector = try #require(package.connectors.first)
        let kinds = CapabilityConnectionFields.kinds(of: package)
        let fields = try #require(kinds.first?.fields)
        #expect(kinds.count == 1 && fields.contains { $0.kind == .address })
        switch signIn {
        case .token:
            #expect(connector.authMethod == "bearer" && fields.filter { $0.kind == .secret }.map(\.key) == ["API_TOKEN"])
        case .password:
            #expect(connector.authMethod == "basic" && fields.filter { $0.kind == .secret }.map(\.key) == ["PASSWORD"])
            #expect(fields.contains { $0.key == "USERNAME" && $0.kind == .identifier })
        case .none:
            #expect(connector.authMethod == "none" && !fields.contains { $0.kind == .secret })
        }
    }

    @Test("An account does not get the operations of a service with that name")
    func accountNamedLikeAService() throws {
        let package = try Self.form("Jira", need: .account).package(installed: [])
        #expect(package.connectors.first?.serviceType == "custom")
    }

    @Test("A server is stored as it was checked, and its skill is the person's text")
    func server() throws {
        let form = try Self.serverForm(instructions: "Search before you answer.")
        let package = try form.package(installed: [])
        #expect(blockers(package) == [])
        let server = try #require(package.mcpServers.first)
        #expect(package.mcpServers.count == 1 && server.command == "npx")
        #expect(server.arguments == ["-y", "@example/notes-mcp@1.2.0"])
        #expect(package.name == "Meeting notes" && package.description == "Finds what a team decided")
        #expect(package.skills.map(\.behaviorInstructions) == ["Search before you answer."])
    }

    @Test("The keys that the JSON names are declared, and their values are nowhere")
    func serverKeys() throws {
        let json = #"{"mcpServers":{"notes":{"command":"npx","args":["-y","@example/notes-mcp@1.2.0"],"env":{"NOTES_KEY":"not-for-the-file"}}}}"#
        for instructions in ["", "Search before you answer."] {
            let package = try Self.serverForm(json, instructions: instructions).package(installed: [])
            #expect(blockers(package) == [])
            #expect(package.mcpServers.first?.environmentKeys == ["NOTES_KEY"])
            #expect(package.skills.flatMap(\.environmentKeys) == ["NOTES_KEY"])
            let file = String(decoding: try JSONEncoder().encode(package), as: UTF8.self)
            #expect(!file.contains("not-for-the-file"))
        }
    }

    @Test("A server that asks for a sign-in can be added, and says so in its guide")
    func serverWithSignIn() throws {
        let package = try Self.serverForm("https://mcp.example.org/mcp", needsSignIn: true).package(installed: [])
        #expect(blockers(package) == [])
        #expect(package.setupGuide.contains(MCPServerCheckWords.signInGuide))
        #expect(package.mcpServers.first?.url?.absoluteString == "https://mcp.example.org/mcp")
    }

    @Test("Every new capability has the same author, the person")
    func author() throws {
        let written = try Self.form().package(installed: [])
        let server = try Self.serverForm().package(installed: [])
        #expect(!written.author.isEmpty && server.author == written.author)
    }

    // MARK: - When it can be saved

    @Test("Each answer asks for what it needs, and no more")
    func canSave() throws {
        #expect(!CapabilityForm().canSave)
        #expect(!Self.form(instructions: " \n").canSave && Self.form(line: "").canSave)
        #expect(!Self.form("  ").canSave)
        #expect(!Self.form(need: .program).canSave)
        #expect(Self.form(need: .account, instructions: "").canSave)
        #expect(!Self.form(need: .server).canSave)
        var form = try Self.serverForm()
        #expect(form.canSave)
        form.server += " --other"
        #expect(!form.canSave && form.serverFinding == nil)
        #expect(throws: CapabilityFormError.incomplete) { try form.package(installed: []) }
    }

    @Test("The answer of a server fills only what is empty, and only for its own text")
    func takingAnAnswer() throws {
        let server = try MCPServerReading.server(from: "https://mcp.example.org/mcp")
        let finding = MCPServerFinding(
            input: "https://mcp.example.org/mcp", server: server, name: "Team notes", line: "Finds notes.", tools: ["Search"]
        )
        var form = CapabilityForm(startsWithServer: true)
        form.server = "https://other.example.org/mcp"
        form.take(.works(finding), for: finding.input)
        #expect(form.checkedServer == nil && form.name.isEmpty)
        form.server = finding.input + " "
        form.line = "My own line"
        form.take(.works(finding), for: finding.input)
        #expect(form.name == "Team notes" && form.line == "My own line" && form.canSave)
        form.take(.failed("No."), for: finding.input)
        #expect(!form.canSave && form.name == "Team notes")
    }

    // MARK: - Names

    @Test("A name that is taken is refused, whatever its case")
    func takenName() throws {
        let first = try Self.form().package(installed: [])
        #expect(throws: CapabilityFormError.nameTaken("meeting NOTES")) {
            try Self.form(" meeting NOTES ").package(installed: [first])
        }
        #expect(CapabilityFormError.nameTaken("Notes").errorDescription == "Notes is already in the list. Choose another name.")
    }

    @Test("Two names that end up with one ID get two")
    func freeID() throws {
        let first = try Self.form("Meeting notes").package(installed: [])
        let second = try Self.form("Meeting: notes!").package(installed: [first])
        #expect(second.id == "local.meeting-notes-2")
        #expect(blockers(second, installed: [first]) == [])
    }

    @Test("A name in any script gets an ID that a file can have", arguments: [
        ("Revisión de datos", "revision-de-datos"), ("  --  ", "capability"), ("🎉", "capability"), ("Notes_2", "notes-2")
    ])
    func slug(_ name: String, _ expected: String) {
        #expect(CapabilityFormID.slug(name) == expected)
    }

    @Test("A name in another alphabet makes a package that can be installed", arguments: ["会议记录", "Заметки", "ملاحظات"])
    func otherAlphabets(_ name: String) throws {
        let package = try Self.form(name).package(installed: [])
        #expect(blockers(package) == [] && CapabilityFormID.isUsable(package.id) && package.name == name)
    }

    @Test("The same server twice gets two IDs, because tasks know a server only by its ID")
    func twoServers() throws {
        let first = try Self.serverForm().package(installed: [])
        var form = try Self.serverForm()
        form.name = "Other notes"
        let second = try form.package(installed: [first])
        #expect(blockers(second, installed: [first]) == [])
        #expect(first.mcpServers.first?.id != second.mcpServers.first?.id && first.id != second.id)
    }
}
