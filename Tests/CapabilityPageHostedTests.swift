import AppKit
import Foundation
import SwiftData
import SwiftUI
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRAPersistence
@testable import ASTRA

/// The pages in a window that nobody sees. No pointer and no other window is
/// touched.
@MainActor
@Suite("Pages of All capabilities in a window", .serialized)
struct CapabilityPageHostedTests {
    private typealias Fixture = CapabilityPagesFixture
    private static var retained: [ModelContainer] = []

    /// Where the person is: these pages, or another one of the window.
    @MainActor
    @Observable
    final class Place { var isHere = true }

    private struct Root: View {
        let place: Place
        let state: CapabilityPagesState
        let actions: CapabilityPageActions

        var body: some View {
            if place.isHere { AllCapabilitiesPages(state: state, actions: actions) } else { Text("Another page") }
        }
    }

    @MainActor
    private struct Stage {
        let window: NSWindow
        let host: NSView
        let place = Place()
        let state = CapabilityPagesState()

        init(directory: CapabilityDirectory, actions: CapabilityPageActions? = nil) throws {
            let container = try ModelContainer(
                for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
            )
            CapabilityPageHostedTests.retained.append(container)
            let root = Root(place: place, state: state, actions: actions ?? CapabilityPageActions())
                .environment(directory).modelContainer(container)
            host = NSHostingView(rootView: root)
            host.frame = NSRect(x: 0, y: 0, width: 800, height: 700)
            window = NSWindow(
                contentRect: NSRect(x: -10_000, y: -10_000, width: 800, height: 700), styleMask: [.borderless],
                backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
        }

        func close() {
            window.makeFirstResponder(nil)
            window.contentView = nil
            window.close()
        }

        func field(holding text: String) -> NSTextField? { Self.field(holding: text, in: host) }

        private static func field(holding text: String, in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable, field.stringValue == text { return field }
            return view.subviews.lazy.compactMap { field(holding: text, in: $0) }.first
        }

        /// Puts `text` in the field, and leaves the keyboard there.
        func type(_ text: String, over old: String) async throws {
            try await CapabilityPageHostedTests.settle { self.field(holding: old) != nil }
            let field = try #require(self.field(holding: old))
            #expect(window.makeFirstResponder(field))
            let editor = try #require(window.firstResponder as? NSTextView)
            editor.selectAll(nil)
            editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            try await CapabilityPageHostedTests.settle { self.field(holding: text) != nil }
        }
    }

    /// Gives the views and the tasks turns until `done`, and counts them: not
    /// the seconds.
    private static func settle(until done: () -> Bool) async throws {
        for _ in 0..<2_000 {
            if done() { return }
            turnRunLoop()
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    private static func turnRunLoop() { RunLoop.current.run(until: Date().addingTimeInterval(0.001)) }

    // MARK: A change that fails as its page closes

    private static let connection = CapabilityRoute.connection(Fixture.id(1), of: "example-notes")

    private static func stageWithConnection() async throws -> Stage {
        var connection = Fixture.connection(1)
        connection.canCheck = false
        let directory = CapabilityDirectory(
            entries: [Fixture.entry(kinds: [Fixture.jira], connections: [connection])], isLoaded: true
        )
        var actions = CapabilityPageActions()
        actions.rename = { _, name in name == "Taken" ? "Another connection has this name." : nil }
        let stage = try Stage(directory: directory, actions: actions)
        stage.state.show(Self.connection)
        try await stage.type("Taken", over: "Team Jira")
        return stage
    }

    @Test("What could not be saved as the page closed shows on the next page")
    func lateFailureInside() async throws {
        let stage = try await Self.stageWithConnection()
        defer { stage.close() }
        stage.state.show(.list)
        try await Self.settle { stage.state.failure?.isLate == false }
        #expect(stage.state.failure?.message == "Name of Team Jira was not saved. Another connection has this name.")
        // It is on screen, so the page of a workspace does not show it again.
        #expect(stage.state.lateFailure == nil)
    }

    @Test("The page of a workspace gets it, and not what the person saw before")
    func lateFailureForTheWorkspace() async throws {
        let stage = try await Self.stageWithConnection()
        defer { stage.close() }
        stage.state.failure = CapabilityFailure(message: "Seen on the page.")
        // The window does the same, in this order.
        stage.state.failure = nil
        stage.place.isHere = false
        try await Self.settle { stage.state.lateFailure != nil }
        #expect(stage.state.lateFailure?.message.hasPrefix("Name of Team Jira was not saved.") == true)
    }

    @Test("After a way out through the bar it waits for the next visit, and shows once")
    func lateFailureForALaterVisit() async throws {
        let stage = try await Self.stageWithConnection()
        defer { stage.close() }
        stage.place.isHere = false
        try await Self.settle { stage.state.lateFailure != nil }
        stage.place.isHere = true
        stage.state.open()
        #expect(stage.state.failure != nil)
        try await Self.settle { stage.state.failure?.isLate == false }
        #expect(stage.state.failure != nil && stage.state.lateFailure == nil)
        stage.state.open()
        #expect(stage.state.failure == nil)
    }

    @Test("A field with the cursor in it is saved before the app quits or the window closes")
    func savedBeforeTheEnd() async throws {
        var connection = Fixture.connection(1)
        connection.canCheck = false
        let directory = CapabilityDirectory(
            entries: [Fixture.entry(kinds: [Fixture.jira], connections: [connection])], isLoaded: true
        )
        var actions = CapabilityPageActions(), names: [String] = []
        actions.rename = { _, name in names.append(name); return nil }
        let stage = try Stage(directory: directory, actions: actions)
        defer { stage.close() }
        stage.state.show(Self.connection)
        try await stage.type("Support Jira", over: "Team Jira")
        // The view learns a turn later that the field has the cursor. Without a
        // pause: the window of another test would take the keyboard in it.
        for _ in 0..<20 { Self.turnRunLoop() }
        #expect(names.isEmpty)
        let nothing = WorkspaceWindowText(documents: [], routines: [], capabilities: [])
        // Nobody waits here: after a yes the app is gone.
        #expect(WorkspaceUnsavedWork.allowsClosing(stage.window, with: nothing, modelContext: nil))
        #expect(names == ["Support Jira"])
    }

    @Test("What is typed for a new connection is there after a look at another page")
    func connectionComesBack() async throws {
        let directory = CapabilityDirectory(entries: [Fixture.entry(kinds: [Fixture.jira])], isLoaded: true)
        var actions = CapabilityPageActions()
        actions.workspaces = [CapabilityWorkspaceRef(id: Fixture.id(1), name: "Example reports")]
        let stage = try Stage(directory: directory, actions: actions)
        defer { stage.close() }
        let route = CapabilityRoute.newConnection(of: "example-notes")
        var form = ConnectionForm(kind: Fixture.jira, workspace: Fixture.id(1))
        form.name = "Team Jira"
        stage.state.setConnectionForm(form, of: "example-notes")
        stage.state.show(route)
        try await stage.type("Support Jira", over: "Team Jira")
        form.name = "Support Jira"
        try await Self.settle { stage.state.connectionForm(of: "example-notes") == form }
        #expect(stage.state.connectionForm(of: "example-notes") == form)
        stage.state.show(.list)
        try await Self.settle { stage.field(holding: "Support Jira") == nil }
        stage.state.show(route)
        try await Self.settle { stage.field(holding: "Support Jira") != nil }
        #expect(stage.field(holding: "Support Jira") != nil)
        #expect(stage.state.connectionForm(of: "example-notes") == form)
    }

    // MARK: What happens to a workspace

    /// The part of the main window that tells the list.
    private struct Feed: View {
        let directory: CapabilityDirectory
        @State private var list = WorkspaceListStore()
        @Environment(\.modelContext) private var modelContext

        var body: some View {
            Color.clear.modifier(CapabilityDirectoryFeed(
                isShown: true, workspaces: list.workspaces(in: modelContext), directory: directory, attention: nil
            ))
        }
    }

    @Test("A workspace that is renamed, archived or deleted is so in the list too, without a new start")
    func workspaceChanges() async throws {
        let container = try ModelContainer(
            for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        Self.retained.append(container)
        let context = container.mainContext
        let kept = Workspace(name: "Kept", primaryPath: ""), other = Workspace(name: "Other", primaryPath: "")
        for workspace in [kept, other] {
            context.insert(workspace)
            WorkspaceCapabilityActivation.mutate(workspace) { $0.enableCapability(ExampleTracker.id) }
        }
        try context.save()
        let directory = CapabilityDirectory(
            checks: CapabilityConnectionCheckStore(defaults: InMemoryDefaults([:])),
            readCatalog: { CapabilityDirectoryCatalog(packages: [ExampleTracker.package]) }
        )
        func names() -> [String] { directory.entry(ExampleTracker.id)?.onIn.map(\.name) ?? [] }
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 100, height: 100), styleMask: [.borderless],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Feed(directory: directory).modelContainer(container))
        window.orderBack(nil)
        defer {
            window.contentView = nil
            window.close()
        }
        try await Self.settle { names() == ["Kept", "Other"] }
        #expect(names() == ["Kept", "Other"])

        kept.name = "Renamed"
        try context.save()
        try await Self.settle { names() == ["Other", "Renamed"] }
        #expect(names() == ["Other", "Renamed"])

        // An archived one stays, after those in use.
        other.archivedAt = Date()
        try context.save()
        try await Self.settle { names() == ["Renamed", "Other"] }
        #expect(directory.entry(ExampleTracker.id)?.onIn.map(\.isArchived) == [false, true])

        context.delete(other)
        try context.save()
        try await Self.settle { names() == ["Renamed"] }
        #expect(names() == ["Renamed"])
    }

    // MARK: Something new

    /// What the disk has. The list reads it off the main actor.
    private final class Disk: @unchecked Sendable {
        private let lock = NSLock()
        private var packages: [PluginPackage] = []
        var catalog: CapabilityDirectoryCatalog {
            lock.lock(); defer { lock.unlock() }
            return CapabilityDirectoryCatalog(packages: packages)
        }
        func add(_ package: PluginPackage) {
            lock.lock(); defer { lock.unlock() }
            packages.append(package)
        }
    }

    private static func directory(_ disk: Disk) async throws -> CapabilityDirectory {
        let container = try ModelContainer(
            for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        retained.append(container)
        let directory = CapabilityDirectory(
            checks: CapabilityConnectionCheckStore(defaults: InMemoryDefaults([:])), readCatalog: { disk.catalog }
        )
        directory.start(modelContext: container.mainContext)
        await directory.settle()
        return directory
    }

    @Test("A capability that was just added opens, also before the list has it")
    func newCapability() async throws {
        let disk = Disk()
        let directory = try await Self.directory(disk)
        let stage = try Stage(directory: directory)
        defer { stage.close() }
        disk.add(Fixture.package())
        #expect(directory.entry("example-notes") == nil)
        stage.state.showNewCapability("example-notes")
        #expect(stage.state.isWaitingForNew)
        try await Self.settle { !stage.state.isWaitingForNew }
        #expect(!stage.state.isWaitingForNew)
        #expect(directory.entry("example-notes") != nil)
        #expect(stage.state.route == .capability("example-notes"))
    }

    @Test("The page does not wait for ever for something that the list leaves out")
    func leftOut() async throws {
        let directory = try await Self.directory(Disk())
        let stage = try Stage(directory: directory)
        defer { stage.close() }
        stage.state.showNewCapability("not-there")
        try await Self.settle { !stage.state.isWaitingForNew }
        #expect(!stage.state.isWaitingForNew)
    }
}
