import Foundation
import Testing
import ASTRACore
@testable import ASTRA

@Suite("All capabilities content")
struct AllCapabilitiesContentTests {
    private typealias Fixture = CapabilityPagesFixture

    private func entry(_ id: String, name: String? = nil, isYours: Bool = false) -> CapabilityEntry {
        Fixture.entry(Fixture.package(id, name: name ?? id), onIn: isYours ? Fixture.places(1...1) : [])
    }

    @Test("What a workspace uses is Yours, also a connection that is off everywhere")
    func groups() {
        let entries = [
            entry("on", isYours: true),
            Fixture.entry(Fixture.package("account"), kinds: [Fixture.jira], connections: [Fixture.connection(1)]),
            entry("unused")
        ]
        let sections = AllCapabilitiesContent.sections(from: entries)
        #expect(sections.map(\.kind) == [.yours, .more])
        #expect(sections[0].items.map(\.id) == ["on", "account"])
        #expect(sections[1].items.map(\.id) == ["unused"])
    }

    @Test("Yours says that it is empty; More to add is left out; a search shows only what it found")
    func emptyGroups() {
        let unused = AllCapabilitiesContent.sections(from: [entry("a")])
        #expect(unused.map(\.kind) == [.yours, .more])
        #expect(unused[0].items.isEmpty && unused[0].emptyText != nil)
        #expect(AllCapabilitiesContent.sections(from: [entry("a", isYours: true)]).map(\.kind) == [.yours])
        #expect(AllCapabilitiesContent.sections(from: [entry("a")], matching: "a").map(\.kind) == [.more])
        #expect(AllCapabilitiesContent.sections(from: [entry("a")], matching: "zzz").isEmpty)
        #expect(AllCapabilitiesContent.sections(from: []).isEmpty)
    }

    @Test("A search finds a name, what it does and a connection, and ignores spaces around it")
    func search() {
        let jira = Fixture.entry(
            Fixture.package("jira", name: "Tickets"), kinds: [Fixture.jira],
            connections: [Fixture.connection(1, name: "Support desk")]
        )
        for query in ["tick", "  TICK ", "notes of your", "support", "team-jira.example"] {
            #expect(AllCapabilitiesContent.sections(from: [jira], matching: query).count == 1, "\(query)")
        }
        #expect(AllCapabilitiesContent.sections(from: [jira], matching: "calendar").isEmpty)
        #expect(!AllCapabilitiesContent.sections(from: [jira], matching: "   ").isEmpty)
    }

    @Test("Only what this person wrote is by them, and not what a source brings under the same name")
    func byYou() {
        let yours = Fixture.entry(Fixture.package(author: "Sam Example"), source: "Sam Example")
        #expect(AllCapabilitiesContent.isByYou(yours, you: ["Sam Example", "sam"]))
        #expect(!AllCapabilitiesContent.isByYou(yours, you: ["Alex Example"]))
        let fromASource = Fixture.entry(Fixture.package(author: "Sam Example"), source: "example-capabilities")
        #expect(!AllCapabilitiesContent.isByYou(fromASource, you: ["Sam Example"]))
        #expect(!AllCapabilitiesContent.isByYou(Fixture.entry(Fixture.package(author: ""), source: ""), you: [""]))

        let written = Fixture.entry(Fixture.package(author: NSUserName()), source: NSUserName())
        #expect(CapabilityPage.instructionsDetail(of: written) == "Written by you")
        #expect(CapabilityPage.instructionsDetail(of: Fixture.entry()) != "Written by you")
    }

    @Test("A capability without a word on what it does leaves no separator behind")
    func noSummary() {
        let silent = PluginPackage(
            id: "example-silent", name: "Counting rules", icon: "text.bubble", description: "", author: NSUserName(),
            category: "Example", tags: [], version: "1.0", skills: [], connectors: [], localTools: [], templates: []
        )
        let entry = Fixture.entry(silent, source: NSUserName())
        #expect(AllCapabilitiesContent.pageLine(for: entry) == "By you")
        #expect(AllCapabilitiesContent.item(for: entry, needsYou: []).spokenLine == "By you")
        #expect(
            AllCapabilitiesContent.pageLine(for: Fixture.entry())
                == "By example-capabilities · Search the notes of your meetings"
        )
    }

    @Test("The line under a capability says where it is used, or who made it")
    func lines() {
        func line(_ entry: CapabilityEntry) -> String { AllCapabilitiesContent.line(for: entry) }
        let one = [Fixture.connection(1)]
        let two = one + [Fixture.connection(2, name: "Support Jira")]
        #expect(line(Fixture.entry()) == "By example-capabilities")
        #expect(line(Fixture.entry(source: "")) == "By an unknown author")
        #expect(line(Fixture.entry(Fixture.package(author: NSUserName()), source: NSUserName())) == "By you")
        #expect(line(Fixture.entry(onIn: Fixture.places(1...1))) == "On in 1 workspace")
        #expect(line(Fixture.entry(onIn: Fixture.places(1...4))) == "On in 4 workspaces")
        #expect(line(Fixture.entry(kinds: [Fixture.jira], onIn: Fixture.places(1...2))) == "Not set up")
        #expect(line(Fixture.entry(kinds: [Fixture.jira], connections: one)) == "Off in every workspace")
        #expect(
            line(Fixture.entry(kinds: [Fixture.jira], connections: two, onIn: Fixture.places(1...3)))
                == "2 connections · On in 3 workspaces"
        )
        // Its sign-in is on this Mac, so it is never "not set up".
        #expect(line(Fixture.entry(kinds: [Fixture.cloud], onIn: Fixture.places(1...2))) == "On in 2 workspaces")
        #expect(
            line(Fixture.entry(onIn: Fixture.places(1...2), isInstalled: false)) == "Its files are not on this Mac any more"
        )
    }

    @MainActor
    @Test("The numbers are about workspaces in use, and the list still has the archived ones")
    func archivedWorkspaces() {
        let old = CapabilityPlace(id: Fixture.id(9), name: "Old site", isArchived: true)
        func line(_ places: [CapabilityPlace]) -> String { AllCapabilitiesContent.line(for: Fixture.entry(onIn: places)) }
        func detail(_ places: [CapabilityPlace]) -> String {
            CapabilityWorkspacesPart.detail(places.map(CapabilityWorkspaceRef.init))
        }
        #expect(line(Fixture.places(1...2) + [old]) == "On in 2 workspaces")
        #expect(line([old]) == "Only in archived workspaces")
        #expect(Fixture.entry(onIn: [old]).isYours)
        #expect(detail(Fixture.places(1...2) + [old]) == "On in 2")
        #expect(detail([old]) == "Only in archived workspaces")
        #expect(detail([]) == "Off in all of them")
        #expect(CapabilityWorkspaceRef(old).isArchived)
    }

    @Test("The line under a connection never says that something waits for a check nobody can make")
    func connectionLine() {
        func entry(_ kind: CapabilityConnectionKind) -> CapabilityEntry { Fixture.entry(kinds: [kind]) }
        var cloud = CapabilityConnection(
            id: Fixture.id(1), packageID: "example", componentID: Fixture.cloud.id, name: "Google Cloud", address: ""
        )
        cloud.canCheck = false
        #expect(entry(Fixture.cloud).line(for: cloud) == "")
        #expect(ConnectionCheckText.mark(of: cloud) == .plain)
        cloud.settings = ["GCP_PROJECT": "example-project"]
        #expect(entry(Fixture.cloud).line(for: cloud) == "example-project")
        cloud.obstacle = .unsafeAddress
        #expect(entry(Fixture.cloud).line(for: cloud) == CapabilityConnectionObstacle.unsafeAddress.sentence)
        #expect(ConnectionCheckText.mark(of: cloud) == .needsYou)

        let jira = Fixture.connection(2)
        #expect(entry(Fixture.jira).line(for: jira) == "team-jira.example.org")
        #expect(ConnectionCheckText.mark(of: jira) == .unknown)
    }

    @Test("The end of a row: set it up, turn it on, a new version, or something that waits for the person")
    func marks() {
        func mark(_ entry: CapabilityEntry, needsYou: Bool = false) -> AllCapabilitiesItem.Mark {
            AllCapabilitiesContent.item(for: entry, needsYou: needsYou ? [entry.id] : []).mark
        }
        let on = Fixture.places(1...1)
        #expect(mark(Fixture.entry()) == .turnOn)
        #expect(mark(Fixture.entry(kinds: [Fixture.cloud])) == .turnOn)
        #expect(mark(Fixture.entry(kinds: [Fixture.jira])) == .setUp)
        #expect(mark(Fixture.entry(onIn: on)) == .none)
        #expect(mark(Fixture.entry(onIn: on, newVersion: .offered("3"))) == .newVersion)
        #expect(mark(Fixture.entry(onIn: on, newVersion: .installed), needsYou: true) == .needsYou)
    }

    @Test("Arrows keep the column, also between the groups and over a short row")
    func arrows() {
        let sections = AllCapabilitiesContent.sections(from:
            ["a", "b", "c"].map { entry($0, isYours: true) } + ["d", "e"].map { entry($0) }
        )
        func moved(_ id: String?, _ direction: AllCapabilitiesContent.Direction, columns: Int = 2) -> String? {
            AllCapabilitiesContent.moved(from: id, direction, columns: columns, in: sections)
        }
        // a b
        // c
        // d e
        #expect(moved(nil, .down) == "a")
        #expect(moved("gone", .up) == "a")
        #expect(moved("a", .right) == "b")
        #expect(moved("b", .right) == "c")
        #expect(moved("b", .down) == "c")
        #expect(moved("c", .down) == "d")
        #expect(moved("e", .up) == "c")
        #expect(moved("d", .left) == "c")
        #expect(moved("a", .up) == "a" && moved("a", .left) == "a")
        #expect(moved("e", .down) == "e" && moved("e", .right) == "e")
        #expect(moved("c", .down, columns: 1) == "d")
        #expect(moved("a", .down, columns: 0) == "b")
        #expect(AllCapabilitiesContent.moved(from: "a", .down, columns: 2, in: []) == nil)
    }

    @Test("The page has as many columns as fit, and always one")
    func columns() {
        #expect(AllCapabilitiesLayout.columns(pageWidth: 300) == 1)
        #expect(AllCapabilitiesLayout.columns(pageWidth: 520) == 1)
        #expect(AllCapabilitiesLayout.columns(pageWidth: 892) == 2)
        // The column of the page has a width of its own.
        #expect(AllCapabilitiesLayout.columns(pageWidth: 4000) == AllCapabilitiesLayout.columns(pageWidth: 1400))
    }

    @MainActor
    @Test("Many workspaces are a few tiles and a number, and never “+1”")
    func tiles() {
        for (count, tiles, rest) in [(0, 0, 0), (3, 3, 0), (4, 4, 0), (5, 5, 0), (6, 4, 2), (25, 4, 21)] {
            let split = CapabilityWorkspaceTiles.split(count, limit: 4)
            #expect(split.tiles == tiles && split.rest == rest, "\(count)")
        }
        let refs = Fixture.places(1...25).map(CapabilityWorkspaceRef.init)
        let names = CapabilityWorkspaceTiles.names(refs, separator: "\n").split(separator: "\n")
        #expect(names.count == CapabilityWorkspaceTiles.maximumNames + 1)
        #expect(names.last == "and 5 more")
        #expect(CapabilityWorkspaceTiles.names(Array(refs.prefix(2)), separator: ", ") == "Example 1, Example 2")
    }

    @MainActor
    @Test("A page lists a few workspaces, or a first part and a button for all of them")
    func workspaceRows() {
        #expect(CapabilityWorkspacesPart.shown(5, showsAll: false) == 5)
        #expect(CapabilityWorkspacesPart.shown(25, showsAll: false) == 4)
        #expect(CapabilityWorkspacesPart.shown(25, showsAll: true) == 25)
    }
}
