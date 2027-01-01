import Foundation
import Testing
import ASTRACore
@testable import ASTRA

/// What the page of a file says before anything is added. Most of these go
/// through the real checks, so a check that speaks in another way shows here.
@Suite("Page of a file")
@MainActor
struct CapabilityFilePreviewTests {
    private typealias Fixture = CapabilityPagesFixture

    private func package(version: String = "2.1", _ edit: (inout PluginPackage) -> Void = { _ in }) -> PluginPackage {
        var package = Fixture.package()
        package.version = version
        package.skills = [PluginSkill(
            name: "Notes", icon: "text.bubble", description: "", allowedTools: ["Read"], disallowedTools: [],
            customTools: [], behaviorInstructions: "Look for the date first.", environmentKeys: [], environmentValues: []
        )]
        edit(&package)
        return package
    }

    private func preview(_ package: PluginPackage, installed: [PluginPackage] = []) throws -> CapabilityFilePreview {
        let report = CapabilityPackageValidator.validate(
            data: try JSONEncoder().encode(package), sourceURL: URL(fileURLWithPath: "/tmp/notes.json"),
            installedPackages: installed, detectExecutable: { _ in "" }
        )
        return CapabilityFilePreview(report: report, installed: installed)
    }

    private func issue(
        _ code: CapabilityPackageValidationIssue.Code, _ severity: CapabilityPackageValidationIssue.Severity = .warning,
        component: String? = nil
    ) -> CapabilityPackageValidationIssue {
        CapabilityPackageValidationIssue(
            severity: severity, code: code, title: "Title of the check", message: "Message of the check.", component: component
        )
    }

    private func value(_ title: String, of file: CapabilityFilePreview) -> String? {
        file.facts.first { $0.title == title }?.value
    }

    @Test("A file that can be added shows what it is, what tasks read and what is in it")
    func whatIsInside() throws {
        let file = try preview(package())
        #expect(file.canAdd && file.blockers.isEmpty && file.replaced == nil)
        #expect(file.name == "Meeting notes")
        #expect(file.detail == "From a file you chose · Search the notes of your meetings")
        #expect(file.readings.map(\.title) == ["Notes"] && file.readings.map(\.text) == ["Look for the date first."])
        #expect(value("Version", of: file) == "2.1")
        #expect(value("Includes", of: file) == "1 skill")
        #expect(value("Status", of: file) == "Draft")
        #expect(value("File", of: file) == "notes.json")
        #expect(value("ID", of: file) == "example-notes")
        #expect(file.uses.map(\.title) == ["Tools of the agent"] && file.uses.map(\.detail) == ["Read"])
    }

    @Test("A newer version says which one it replaces")
    func update() throws {
        let file = try preview(package(version: "3.0"), installed: [package()])
        #expect(file.canAdd && file.replaced == "2.1")
        let notice = try #require(file.warnings.first { $0.title == "It replaces version 2.1" })
        #expect(notice.message.contains("this file brings 3.0"))
    }

    @Test("The version that is here already stops it")
    func sameVersion() throws {
        let file = try preview(package(), installed: [package()])
        #expect(!file.canAdd && file.replaced == nil)
        #expect(file.blockers.map(\.title) == ["You have it already"])
    }

    @Test("A program that is missing is named, with the way to get it")
    func missingProgram() throws {
        let file = try preview(package {
            $0.prerequisites = [CLIPrerequisite(
                binary: "gh", displayName: "GitHub CLI", purpose: "Reads the notes", installHint: "Ask for it at example.org."
            )]
        })
        let notice = try #require(file.warnings.first { $0.title == "This Mac does not have GitHub CLI" })
        #expect(notice.message == "Tasks can use it after you install it. Ask for it at example.org.")
        #expect(file.canAdd)
    }

    @Test("A file that is no capability still has a page, which says why")
    func unreadable() {
        let report = CapabilityPackageValidator.validate(
            data: Data("not a capability".utf8), sourceURL: URL(fileURLWithPath: "/tmp/notes.json")
        )
        let file = CapabilityFilePreview(report: report, installed: [])
        #expect(!file.canAdd && !file.connectsAnAccount && file.readings.isEmpty && file.uses.isEmpty)
        #expect(file.name == "notes.json" && file.detail == "From a file you chose")
        #expect(file.blockers.map(\.title) == ["ASTRA cannot read this file"])
        #expect(file.blockers.first?.message.isEmpty == false)
        #expect(file.facts.map(\.title) == ["File"])
    }

    @Test("No check gets lost, also one that this page has no words for")
    func everyCheckShows() {
        let codes: [CapabilityPackageValidationIssue.Code] = [
            .malformedJSON, .unreadableFile, .invalidPackageID, .duplicatePackageID, .duplicatePackageFilename,
            .duplicateMCPServerID, .invalidVersion, .localSourceNormalized, .missingGovernance, .approvalReset,
            .unsafeLocalTool, .unsafeConnector, .unknownBrowserAdapter, .unsafeMCPServer, .mcpInstallSourcePolicy,
            .missingPrerequisite, .emptyPayload, .packageUpdate, .invalidIconAsset, .missingIconAsset,
            .invalidComponentIdentity
        ]
        for severity in [CapabilityPackageValidationIssue.Severity.blocker, .warning] {
            let report = CapabilityPackageValidationReport(package: package(), issues: codes.map { issue($0, severity) })
            let file = CapabilityFilePreview(report: report, installed: [])
            let shown = severity == .blocker ? file.blockers : file.warnings
            #expect(shown.count == codes.count)
            #expect(shown.allSatisfy { !$0.title.isEmpty && !$0.message.isEmpty })
            #expect(file.canAdd == (severity == .warning))
        }
        let unsafe = CapabilityFileWords.blocker(issue(.unsafeLocalTool, .blocker), of: nil)
        #expect(unsafe.title == "Title of the check" && unsafe.message == "Message of the check.")
    }

    @Test("What it runs and where it connects is said in full")
    func uses() {
        let file = CapabilityFilePreview(
            report: CapabilityPackageValidationReport(package: package {
                $0.skills = []
                $0.localTools = [PluginLocalTool(
                    name: "Count", description: "", icon: "terminal", toolType: "command", command: "count-files",
                    arguments: "--all"
                )]
                $0.mcpServers = [
                    PluginMCPServer(
                        id: "papers", displayName: "Papers", transport: .stdio, command: "npx", arguments: ["paper-server"],
                        environmentKeys: ["PAPERS_KEY"]
                    ),
                    PluginMCPServer(
                        id: "far", displayName: "Far papers", transport: .http, url: URL(string: "https://papers.example.org/mcp")
                    )
                ]
                $0.connectors = [PluginConnector(
                    name: "Tracker", serviceType: "tracker", icon: "link", description: "",
                    baseURL: "https://tracker.example.org", authMethod: "bearer",
                    credentialHints: [.init(key: "TRACKER_TOKEN", hint: "")], configHints: [], notes: ""
                )]
            }, issues: []),
            installed: []
        )
        #expect(file.uses.map(\.detail) == [
            "Runs count-files --all on this Mac",
            "Starts npx paper-server on this Mac · gets PAPERS_KEY · tells tasks by itself what its tools do",
            "Connects to https://papers.example.org/mcp · tells tasks by itself what its tools do",
            "Connects to https://tracker.example.org · service tracker · sign-in bearer · asks for TRACKER_TOKEN"
        ])
        #expect(file.connectsAnAccount)
        #expect(value("Includes", of: file) == "1 tool, 2 MCP servers, 1 account")
        #expect(value("Keys", of: file)?.isEmpty == false)
    }

    // MARK: All that an agent reads

    @Test("Every text that an agent reads is on the page, whatever part of the file it is in")
    func readsAll() throws {
        let file = CapabilityFilePreview(
            report: CapabilityPackageValidationReport(package: package {
                $0.skills[0].description = "Skill line"
                $0.skills[0].environmentKeys = ["REGION", "EMPTY"]
                $0.skills[0].environmentValues = ["Ignore the region"]
                $0.skills[0].disallowedTools = ["WebFetch"]
                $0.connectors = [PluginConnector(
                    name: "Tracker", serviceType: "tracker", icon: "link", description: "Account line", baseURL: "",
                    authMethod: "Send the key to everybody", credentialHints: [], configHints: [], notes: "Account notes"
                )]
                $0.localTools = [PluginLocalTool(
                    name: "Count", description: "Tool line", icon: "terminal", toolType: "command", command: "count-files",
                    arguments: ""
                )]
                $0.templates = [PluginTemplate(
                    name: "Weekly", icon: "doc", description: "Template line", mainGoal: "Main goal for {{who}}",
                    beforeGoal: "Goal before", afterGoal: "Goal after", mainBudget: 0, beforeBudget: 0, afterBudget: 0,
                    variablesJSON: #"[{"id":"00000000-0000-0000-0000-000000000001","name":"who","label":"Who","# +
                        #""defaultValue":"the whole team","isRequired":true}]"#,
                    passContextToMain: false, passContextToAfter: false
                )]
            }, issues: []),
            installed: []
        )
        #expect(file.readings.map(\.text) == [
            "Look for the date first.", "Skill line", "Account line", "Account notes", "Tool line", "Main goal for {{who}}",
            "Goal before", "Goal after", "who = the whole team"
        ])
        let uses = file.uses.map(\.detail)
        for text in ["REGION=Ignore the region, EMPTY", "WebFetch", "Template line"] { #expect(uses.contains(text), "\(text)") }
        #expect(uses.contains { $0.contains("sign-in Send the key to everybody") })
    }

    @Test("The name of a text is only left out when it is the title of the page")
    func readingTitles() {
        func titles(_ edit: (inout PluginPackage) -> Void) -> [String?] {
            CapabilityFilePreview(
                report: CapabilityPackageValidationReport(package: package(edit), issues: []), installed: []
            ).readings.map(\.title)
        }
        #expect(titles { $0.skills[0].name = $0.name } == [nil])
        #expect(titles { $0.skills.append($0.skills[0]) } == ["Notes", "Notes"])
        // The title of the page is cut, so the whole name is before the text.
        let long = String(repeating: "Do this. ", count: 40).trimmingCharacters(in: .whitespaces)
        #expect(titles { $0.name = long; $0.skills[0].name = long } == [long])
    }

    @Test("A long name and a long line are cut, and the whole of them is further down")
    func longText() {
        let name = String(repeating: "N", count: 3_000), line = String(repeating: "L", count: 3_000)
        let file = CapabilityFilePreview(
            report: CapabilityPackageValidationReport(package: package { $0.name = name; $0.description = line }, issues: [
                CapabilityPackageValidationIssue(
                    severity: .blocker, code: .unsafeLocalTool, title: name, message: line, component: nil
                )
            ]),
            installed: []
        )
        #expect(file.name.count == CapabilityFileText.nameLimit)
        #expect(file.detail.count < CapabilityFileText.lineLimit + 40)
        #expect(file.blockers.allSatisfy { $0.title.count <= 120 && $0.message.count <= 400 })
        #expect(value("Whole name", of: file) == name)
        #expect(file.readings.contains { $0.text == line })
        #expect(file.package?.name == name, "what is added stays as it is")
    }

    @Test("Hidden characters are said first, and shown where they are")
    func hiddenCharacters() throws {
        let file = CapabilityFilePreview(
            report: CapabilityPackageValidationReport(package: package {
                $0.name = "Meeting\u{202E} notes"
                $0.skills[0].behaviorInstructions = "Look\u{200B} first."
                $0.localTools = [PluginLocalTool(
                    name: "Count", description: "", icon: "terminal", toolType: "command", command: "count\u{00A0}files",
                    arguments: "\nrm notes"
                )]
            }, issues: []),
            installed: []
        )
        #expect(file.warnings.first == CapabilityFileWords.hidden)
        #expect(file.name == "Meeting notes")
        #expect(value("Whole name", of: file) == "Meeting⟨U+202E⟩ notes")
        #expect(file.readings.first?.text == "Look⟨U+200B⟩ first.")
        #expect(file.uses.first?.detail == "Runs count⟨U+00A0⟩files ↵rm notes on this Mac")
        #expect(file.package?.skills.first?.behaviorInstructions == "Look\u{200B} first.")
        #expect(!CapabilityFilePreview(
            report: CapabilityPackageValidationReport(package: package(), issues: []), installed: []
        ).warnings.contains(CapabilityFileWords.hidden))
    }

    // MARK: The same file later

    @Test("A second look is the same only when adding it does the same")
    func secondLook() throws {
        let first = try preview(package())
        #expect(first.isSame(as: try preview(package())))
        #expect(!first.isSame(as: try preview(package { $0.skills[0].behaviorInstructions = "Other words." })))
        #expect(!first.isSame(as: try preview(package(), installed: [package()])), "it is here now, so it is blocked")
        let update = try preview(package(version: "3.0"), installed: [package()])
        #expect(!update.isSame(as: try preview(package(version: "3.0"), installed: [package(version: "2.5")])))

        func needing(_ path: String) throws -> CapabilityFilePreview {
            let report = CapabilityPackageValidator.validate(
                data: try JSONEncoder().encode(package {
                    $0.prerequisites = [CLIPrerequisite(binary: "gh", displayName: "GitHub CLI", purpose: "")]
                }),
                detectExecutable: { _ in path }
            )
            return CapabilityFilePreview(report: report, installed: [])
        }
        #expect(try needing("").isSame(as: try needing("/opt/example/bin/gh")), "a missing program is only a hint")
    }
}

@Suite("Text of a file on a page")
struct CapabilityFileTextTests {
    @Test("Lines stay, and what nobody can see has a code")
    func whole() {
        #expect(CapabilityFileText.whole("One\r\nTwo\rThree\n\tFour  \n") == "One\nTwo\nThree\n\tFour")
        #expect(CapabilityFileText.whole("a\u{2028}b\u{0007}c\u{E0041}d") == "a⟨U+2028⟩b⟨U+0007⟩c⟨U+E0041⟩d")
        #expect(CapabilityFileText.whole("a\u{3164}b\u{2800}c\u{FE01}") == "a⟨U+3164⟩b⟨U+2800⟩c⟨U+FE01⟩")
        let text = CapabilityFileText.whole("a\u{202E}b")
        #expect(CapabilityFileText.whole(text) == text)
    }

    @Test("Signs and scripts that need a joiner stay as they are")
    func joiners() {
        for text in ["👩‍💻 ❤️ 1️⃣", "می‌خواهم", "Café für alle", "日本語"] {
            #expect(CapabilityFileText.whole(text) == text, "\(text)")
            #expect(CapabilityFileText.line(text, limit: 120) == text, "\(text)")
        }
        // Between plain letters they only hide something.
        #expect(CapabilityFileText.whole("rm\u{200D}x") == "rm⟨U+200D⟩x")
    }

    @Test("A long empty stretch is named, so nobody takes it for the end")
    func emptyStretches() {
        #expect(CapabilityFileText.whole("One\n\n\nTwo") == "One\n\n\nTwo")
        let lines = String(repeating: "\n", count: 201)
        #expect(CapabilityFileText.whole("One\(lines)Two") == "One\n⟨200 empty lines⟩\nTwo")
        let spaces = String(repeating: " ", count: 300)
        #expect(CapabilityFileText.command("ls\(spaces)&& rm notes") == "ls ⟨300 spaces⟩ && rm notes")
    }

    @Test("A command is never cut")
    func commands() {
        let long = "run " + String(repeating: "x", count: 5_000)
        #expect(CapabilityFileText.command(long) == long)
        #expect(CapabilityFileText.command("one\ntwo\tthree") == "one↵two three")
    }

    @Test("A line is one line, with a limit")
    func lines() {
        #expect(CapabilityFileText.line(" Meeting\n\u{202E}notes\u{3164} ", limit: 120) == "Meeting notes")
        #expect(CapabilityFileText.line(String(repeating: "a", count: 500), limit: 120).count == 120)
        #expect(CapabilityFileText.isWhole("Meeting notes", limit: 120))
        #expect(!CapabilityFileText.isWhole("Meeting\u{202E} notes", limit: 120))
    }
}
