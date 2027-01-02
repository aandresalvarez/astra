import Foundation
import Testing
import ASTRACore
@testable import ASTRA

@Suite("Changing a capability on its page")
struct CapabilityFormEditTests {
    private func account() throws -> PluginPackage {
        var package = try CapabilityFormTests.form(need: .account).package(installed: [])
        package.setupGuide = "Ask the team for a token."
        package.tags = ["notes"]
        return package
    }

    @Test("Only the name, the line and the text change, and the version goes up")
    func keepsTheRest() throws {
        let package = try account()
        var form = CapabilityForm(editing: package)
        #expect(form.name == package.name && form.line == package.description)
        #expect(form.instructions == "Look in the notes of the team first.")
        form.name = "Notes of the team"
        form.line = "Another line"
        form.instructions = "Another text."
        let changed = try form.package(installed: [package])

        #expect(changed.id == package.id && changed.version == "1.0.1")
        #expect(changed.name == "Notes of the team" && changed.description == "Another line")
        #expect(changed.skills.map(\.behaviorInstructions) == ["Another text."])
        #expect(changed.skills.first?.name == "Notes of the team" && changed.skills.first?.description == "Another line")
        #expect(changed.skills.map(CapabilityResourceOrigin.componentID(for:)) == package.skills.map(CapabilityResourceOrigin.componentID(for:)))

        var expected = package
        expected.version = changed.version
        expected.name = changed.name
        expected.description = changed.description
        expected.skills = changed.skills
        #expect(changed == expected)
        let report = CapabilityPackageValidator.validate(package: changed, installedPackages: [package], checkPrerequisites: false)
        #expect(report.blockers.map(\.message) == [])
    }

    @Test("A skill of an older package keeps its identity when the name changes")
    func skillWithoutID() throws {
        var package = try account()
        package.skills[0].id = nil
        let before = CapabilityResourceOrigin.componentID(for: package.skills[0])
        var form = CapabilityForm(editing: package)
        form.name = "Notes of the team"
        let changed = try form.package(installed: [package])
        #expect(CapabilityResourceOrigin.componentID(for: changed.skills[0]) == before)
    }

    @Test("A text that nobody touched goes back as it was, with its lines")
    func sameText() throws {
        var package = try account()
        package.skills[0].behaviorInstructions = "\n  One.\n\nTwo.  \n"
        var form = CapabilityForm(editing: package)
        form.line = "Another line"
        #expect(try form.package(installed: [package]).skills[0].behaviorInstructions == "\n  One.\n\nTwo.  \n")
    }

    @Test("One without a text gets a skill when the person writes one")
    func firstText() throws {
        let package = try CapabilityFormTests.form(need: .account, instructions: "").package(installed: [])
        #expect(package.skills.isEmpty)
        var form = CapabilityForm(editing: package)
        #expect(form.canSave)
        form.instructions = "Ask for the last week."
        let changed = try form.package(installed: [package])
        #expect(changed.skills.map(\.behaviorInstructions) == ["Ask for the last week."])
        #expect(changed.connectors == package.connectors)
    }

    @Test("The text of a server that only brought its keys is nobody's, until someone writes one")
    func textThatNobodyWrote() throws {
        let json = #"{"mcpServers":{"notes":{"command":"npx","args":["-y","notes-mcp@1.0.0"],"env":{"NOTES_KEY":"example-value"}}}}"#
        let package = try CapabilityFormTests.serverForm(json).package(installed: [])
        #expect(package.skills.map(\.environmentKeys) == [["NOTES_KEY"]])
        #expect(CapabilityPage.instructions(of: package).isEmpty)

        var form = CapabilityForm(editing: package)
        #expect(form.instructions.isEmpty)
        form.line = "Another line"
        #expect(try form.package(installed: [package]).skills.map(\.behaviorInstructions) == package.skills.map(\.behaviorInstructions))

        form.instructions = "Only the notes of this year."
        let changed = try form.package(installed: [package])
        #expect(changed.skills.map(\.environmentKeys) == [["NOTES_KEY"]])
        #expect(CapabilityPage.instructions(of: changed) == "Only the notes of this year.")
    }

    @Test("A text is needed where nothing else is there")
    func textIsNeeded() throws {
        var form = CapabilityForm(editing: try CapabilityFormTests.form().package(installed: []))
        form.instructions = " "
        #expect(!form.canSave)
    }

    @Test("Its own name is not taken, another one's is")
    func names() throws {
        let package = try account()
        let other = try CapabilityFormTests.form("Other").package(installed: [package])
        var form = CapabilityForm(editing: package)
        #expect(throws: Never.self) { try form.package(installed: [package, other]) }
        form.name = "other"
        #expect(throws: CapabilityFormError.nameTaken("other")) { try form.package(installed: [package, other]) }
    }

    @Test("What this page cannot show whole is not changed here")
    func canEdit() throws {
        var package = try account()
        #expect(CapabilityForm.canEdit(package))
        var second = package.skills[0]
        second.id = "second"
        second.name = "Second"
        package.skills.append(second)
        #expect(!CapabilityForm.canEdit(package))
        #expect(throws: CapabilityFormError.notEditable(package.name)) {
            try CapabilityForm(editing: package).package(installed: [package])
        }
        package.skills[1].behaviorInstructions = " "
        #expect(CapabilityForm.canEdit(package))
        package.version = "newest"
        #expect(!CapabilityForm.canEdit(package))
        for shipped in PluginCatalog.builtInPackages { #expect(!CapabilityForm.canEdit(shipped)) }
    }

    @Test("The next version", arguments: [("1.0.0", "1.0.1"), ("2.1", "2.1.1"), ("1.4.9", "1.4.10")])
    func versions(_ version: String, _ next: String) throws {
        var package = try account()
        package.version = version
        #expect(CapabilityFormEdit.nextVersion(of: package) == next)
    }
}
