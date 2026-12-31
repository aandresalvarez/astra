import Foundation
import Testing
@testable import ASTRA

/// Which rows the Capabilities page has, where they are, and what they say.
@Suite("Workspace capability layout")
@MainActor
struct WorkspaceCapabilityLayoutTests {
    private typealias Facts = WorkspaceCapabilityFacts
    private typealias Group = WorkspaceCapabilityGroup
    private typealias Words = WorkspaceCapabilityWords

    private static func item(
        _ name: String, isOn: Bool, takesConnections: Bool = false, connections: [Facts.Connection] = []
    ) -> Facts.Item {
        Facts.Item(
            id: name.lowercased(), name: name, symbolName: "", detail: "What \(name) does",
            source: .package(takesConnections: takesConnections), isOn: isOn, connections: connections
        )
    }

    private static func connection(
        _ name: String, isOn: Bool = true, isDefault: Bool = false, address: String = "jira.example.org"
    ) -> Facts.Connection {
        Facts.Connection(id: UUID(), name: name, address: address, isOn: isOn, isDefault: isDefault)
    }

    private static func other(_ name: String, in workspaces: [String] = ["Example notes"]) -> WorkspaceCapabilityLibrary.Connection {
        .init(id: UUID(), name: name, address: "jira.example.org", workspaces: workspaces)
    }

    private static func library(
        _ name: String, _ connections: [WorkspaceCapabilityLibrary.Connection]
    ) -> WorkspaceCapabilityLibrary {
        .init(entries: [.init(
            id: name.lowercased(), name: name, symbolName: "", detail: "What \(name) does", includes: "1 skill",
            takesConnections: true, connections: connections
        )])
    }

    private static func groups(
        _ items: [Facts.Item], _ library: WorkspaceCapabilityLibrary = .init()
    ) -> [Group] {
        Group.all(in: Facts(items: items), library: library)
    }

    private static func names(_ arrangement: WorkspaceCapabilityLayout.Arrangement) -> [String] {
        arrangement.sections.map(\.group.item.name)
    }

    // MARK: Order

    @Test("What is on comes first, and a switch moves no row")
    func orderStays() {
        let layout = WorkspaceCapabilityLayout()
        let start = Self.groups([Self.item("Alpha", isOn: false), Self.item("Beta", isOn: true), Self.item("Gamma", isOn: true)])
        #expect(Self.names(layout.arrange(start)) == ["Beta", "Gamma", "Alpha"])

        let changed = Self.groups([Self.item("Alpha", isOn: true), Self.item("Beta", isOn: false), Self.item("Gamma", isOn: true)])
        #expect(Self.names(layout.arrange(changed)) == ["Beta", "Gamma", "Alpha"])
        // Asked again for the same rows, it says the same.
        #expect(layout.arrange(changed) == layout.arrange(changed))
        // The next visit starts with a new order.
        #expect(Self.names(WorkspaceCapabilityLayout().arrange(changed)) == ["Alpha", "Gamma", "Beta"])
    }

    @Test("A new capability goes to the end, and a used one stays when the workspace loses it")
    func newAndLostRows() {
        let layout = WorkspaceCapabilityLayout()
        let start = Self.groups([Self.item("Beta", isOn: true), Self.item("Gamma", isOn: true)])
        _ = layout.arrange(start)
        #expect(Self.names(layout.arrange(Self.groups([
            Self.item("Alpha", isOn: true), Self.item("Beta", isOn: true), Self.item("Gamma", isOn: true)
        ]))) == ["Beta", "Gamma", "Alpha"])

        layout.keep(start[0])
        let left = layout.arrange(Self.groups([Self.item("Alpha", isOn: true)]))
        #expect(Self.names(left) == ["Beta", "Alpha"])
        #expect(left.sections[0].group.item.isOn == false)
    }

    @Test("The order may still change while the library loads, but not after a press")
    func provisionalOrder() {
        let before = Self.groups([Self.item("Beta", isOn: false)])
        let after = Self.groups([Self.item("Alpha", isOn: false), Self.item("Beta", isOn: false)])
        let untouched = WorkspaceCapabilityLayout()
        _ = untouched.arrange(before, isComplete: false)
        #expect(Self.names(untouched.arrange(after)) == ["Alpha", "Beta"])

        let pressed = WorkspaceCapabilityLayout()
        _ = pressed.arrange(before, isComplete: false)
        pressed.keep(before[0])
        #expect(Self.names(pressed.arrange(after)) == ["Beta", "Alpha"])
    }

    @Test("Many that are off wait behind one line, and nothing that is on does")
    func foldedCapabilities() {
        let off = (1...20).map { Self.item("Off \($0)", isOn: false) }
        let on = (1...20).map { Self.item("On \($0)", isOn: true) }
        let layout = WorkspaceCapabilityLayout()
        let shown = layout.arrange(Self.groups(off + on))
        #expect(shown.sections.filter(\.group.item.isOn).count == 20)
        #expect(shown.sections.count + shown.folded == 40)
        #expect(shown.folded > 1)
        #expect(layout.arrange(Self.groups(off + on), showsFolded: true).folded == 0)
        // The row somebody came for is on the page.
        #expect(Self.names(WorkspaceCapabilityLayout().arrange(Self.groups(off + on), opened: "off 20")).contains("Off 20"))
        // A line for one row would take the place of that row.
        for count in 1...20 {
            #expect(WorkspaceCapabilityLayout().arrange(Self.groups(Array(off.prefix(count)))).folded != 1)
        }
    }

    // MARK: Connections

    @Test("The connections of other workspaces come after the own ones, once each")
    func otherConnections() throws {
        let own = Self.connection("Team Jira")
        let same = WorkspaceCapabilityLibrary.Connection(id: own.id, name: "Team Jira", address: "", workspaces: ["Example reports"])
        let group = try #require(Self.groups(
            [Self.item("Jira", isOn: true, takesConnections: true, connections: [own])],
            Self.library("Jira", [same, Self.other("Another Jira")])
        ).first)
        #expect(group.connections.map(\.name) == ["Team Jira", "Another Jira"])
        #expect(group.connections.map(\.isHere) == [true, false])
        #expect(group.connections.map(\.isOn) == [true, false])
    }

    @Test("Many connections of other workspaces wait behind one line, and an own one never does")
    func foldedConnections() throws {
        let others = (1...9).map { Self.other("Jira \($0)") }
        let item = Self.item("Jira", isOn: true, takesConnections: true, connections: [Self.connection("Team Jira")])
        let layout = WorkspaceCapabilityLayout()
        let groups = Self.groups([item], Self.library("Jira", others))
        let section = try #require(layout.arrange(groups).sections.first)
        #expect(section.connections.map(\.name) == ["Team Jira"])
        #expect(section.folded == 9)

        let open = try #require(layout.arrange(groups, open: ["jira"]).sections.first)
        #expect(open.connections.count == 10)
        #expect(open.folded == 0)

        let used = try #require(WorkspaceCapabilityLayout().arrange(groups, opened: others[8].id.uuidString).sections.first)
        #expect(used.connections.contains { $0.id == others[8].id })
    }

    @Test("A connection keeps its place when it comes from another workspace")
    func connectionOrderStays() throws {
        let team = Self.connection("Team Jira"), other = Self.other("Another Jira")
        let layout = WorkspaceCapabilityLayout()
        func names(_ connections: [Facts.Connection]) throws -> [String] {
            let item = Self.item("Jira", isOn: true, takesConnections: true, connections: connections)
            return try #require(layout.arrange(Self.groups([item], Self.library("Jira", [other]))).sections.first)
                .connections.map(\.name)
        }
        #expect(try names([team]) == ["Team Jira", "Another Jira"])
        let added = Facts.Connection(id: other.id, name: other.name, address: "", isOn: true, isDefault: false)
        #expect(try names([added, team]) == ["Team Jira", "Another Jira"])
    }

    // MARK: Words

    @Test("With two connections on, the capability says which one tasks use")
    func defaultSentence() {
        func detail(_ connections: [Facts.Connection]) -> String {
            Words.detail(of: Self.groups([Self.item("Jira", isOn: true, takesConnections: true, connections: connections)])[0])
        }
        let team = Self.connection("Team Jira", isDefault: true)
        #expect(detail([team, Self.connection("Support Jira")]) == "Tasks use Team Jira unless you name the other one")
        #expect(detail([team, Self.connection("Support Jira"), Self.connection("Third Jira")])
            == "Tasks use Team Jira unless you name another one")
        // One that is off is no choice for a task.
        #expect(detail([team, Self.connection("Support Jira", isOn: false)]) == "What Jira does")
    }

    @Test("A capability that is on without a connection says it, and keeps a switch of its own")
    func onWithoutConnection() throws {
        func section(
            isOn: Bool = true, _ connections: [Facts.Connection] = [], library: WorkspaceCapabilityLibrary = .init()
        ) throws -> WorkspaceCapabilityLayout.Section {
            let item = Self.item("Jira", isOn: isOn, takesConnections: true, connections: connections)
            return try #require(WorkspaceCapabilityLayout().arrange(Self.groups([item], library)).sections.first)
        }
        let none = try section()
        #expect(none.group.isOnWithoutConnection && !none.isMerged)
        #expect(Words.detail(of: none.group) == Words.noConnection)

        // One row for both would show the switch of the connection, which is off.
        for section in [
            try section([Self.connection("Team Jira", isOn: false)]),
            try section(library: Self.library("Jira", [Self.other("Team Jira")]))
        ] {
            #expect(section.group.isOnWithoutConnection && !section.isMerged)
            #expect(Words.detail(of: section.group) == Words.noConnectionOn)
        }

        let works = try section([Self.connection("Team Jira")])
        #expect(!works.group.isOnWithoutConnection && works.isMerged)
        let off = try section(isOn: false, [Self.connection("Team Jira", isOn: false)])
        #expect(!off.group.isOnWithoutConnection && off.isMerged)
        #expect(Words.detail(of: off.group) == "What Jira does")
        // One without connections is never without one.
        #expect(!Self.groups([Self.item("GitHub", isOn: true)])[0].isOnWithoutConnection)
    }

    @Test("A row with one connection says its name only when that says more")
    func mergedDetail() {
        func detail(_ connection: Facts.Connection) -> String {
            let group = Self.groups([Self.item("Jira Workflow", isOn: true, takesConnections: true, connections: [connection])])[0]
            return Words.detail(of: group, merging: group.connections[0])
        }
        #expect(detail(Self.connection("Team Jira")) == "Team Jira")
        #expect(detail(Self.connection("Jira")) == "What Jira Workflow does")
    }

    @Test("A connection of another workspace says where it is on, and never where it is off")
    func places() {
        #expect(Words.places([]) == "Off everywhere")
        #expect(Words.places(["Example notes"]) == "In Example notes")
        #expect(Words.places(["Example notes", "Example site"]) == "In Example notes and Example site")
        #expect(Words.places(["A", "B", "C"]) == "In 3 workspaces")
        let group = Self.groups([], Self.library("Jira", [Self.other("Team Jira")]))[0]
        #expect(Words.detail(of: group.connections[0]) == "jira.example.org \u{00B7} In Example notes")
    }

    @Test("An address reads as on the other pages")
    func addresses() {
        let connection = Self.connection("Team Jira", address: "https://jira.example.org/")
        let here = Self.groups([Self.item("Jira", isOn: true, takesConnections: true, connections: [connection])])[0]
        #expect(Words.detail(of: here.connections[0]) == "jira.example.org")
        #expect(Words.connectionSummary(here.connections[0]) == "Team Jira, jira.example.org")
    }

    @Test("The words promise the next run and no wall around the projects")
    func trueWords() {
        #expect(Words.switchHelp(isOn: false, workspace: "Example reports").contains("next run"))
        #expect(Words.switchHelp(isOn: true, workspace: "Example reports").contains("runs now keeps it"))
        #expect(Words.projectsNote == "Tasks look here first. This does not stop them from reading other projects.")
        #expect(Words.projectsPrompt(.init(here: "", everywhere: "ENG")) == "ENG, as everywhere")
        #expect(Words.projectsPrompt(.init()) == Words.projectsExample)
        let shared = Self.groups([], Self.library("Jira", [Self.other("Team Jira")]))[0].connections[0]
        #expect(Words.switchHelp(isOn: false, workspace: "Example reports", connection: shared).contains("same key"))
    }
}
