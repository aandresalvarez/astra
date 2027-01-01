import AppKit
import SwiftData
import SwiftUI
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// The Capabilities page of a workspace in a real window: what is left of a
/// change that was not saved, or not finished.
@Suite("Workspace capability page in a window", .serialized)
@MainActor
struct WorkspaceCapabilityPageHostedTests {
    /// Retained for the process: a released container traps a later suite.
    private static var retained: [ModelContainer] = []

    private struct Refused: LocalizedError {
        var errorDescription: String? { "The change could not be saved." }
    }

    @Observable
    final class Navigation {
        var showsPage = true
        @ObservationIgnored var attempts: [String] = []
        @ObservationIgnored var error: Error? = Refused()
    }

    private struct Window: View {
        let workspace: Workspace
        let rows: WorkspaceShellCapabilityRows
        let connection: UUID
        let navigation: Navigation
        var state: WorkspaceCapabilityPageState?

        var body: some View {
            ZStack {
                if navigation.showsPage {
                    WorkspaceCapabilityPage(
                        workspace: workspace, rows: rows, routes: .onlyManage {}, opened: connection.uuidString,
                        writer: WorkspaceCapabilityWriter(
                            setConnection: { _, _, _, _ in }, setCapability: { _, _, _ in },
                            setOwn: { _, _, _, _ in }, makeDefault: { _, _, _ in },
                            setProjects: { projects, _, _, _ in
                                navigation.attempts.append(projects)
                                if let error = navigation.error { throw error }
                            },
                            update: { _ in }
                        ),
                        state: state
                    )
                }
            }
        }
    }

    @Test("A text that is refused while the page closes is on the page again at the next visit")
    func refusedWhileLeaving() throws {
        let container = try ModelContainer(
            for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        Self.retained.append(container)
        let workspace = Workspace(name: "Example reports", primaryPath: "")
        container.mainContext.insert(workspace)
        try container.mainContext.save()
        let connection = UUID()
        let rows = WorkspaceShellCapabilityRows()
        rows.show(WorkspaceCapabilityFacts(items: [.init(
            id: "jira-workflow", name: "Jira", symbolName: "", detail: "Reads tickets",
            source: .package(takesConnections: true), isOn: true,
            connections: [.init(
                id: connection, name: "Team Jira", address: "jira.example.org", isOn: true, isDefault: true,
                projects: .init(here: "ENG", everywhere: "")
            )]
        )]), for: workspace)
        let navigation = Navigation()
        let (window, host) = Self.show(
            Window(workspace: workspace, rows: rows, connection: connection, navigation: navigation), container
        )
        defer { Self.close(window) }
        func projectsField() -> NSTextField? { Self.field(holding: "ENG", in: host) }
        func waiting() -> WorkspaceShellCapabilityRows.UnsavedProjects? {
            rows.unsavedProjects(of: connection, in: workspace.id)
        }

        Self.settle { projectsField() != nil }
        let field = try #require(projectsField())
        #expect(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText("ENG, OPS", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        Self.settle { field.stringValue == "ENG, OPS" }
        #expect(navigation.attempts.isEmpty)

        // As with a link of the bar: the page goes, and nobody pressed Return.
        navigation.showsPage = false
        Self.settle { waiting() != nil }
        #expect(navigation.attempts.last == "ENG, OPS")
        #expect(waiting()?.text == "ENG, OPS")
        #expect(waiting()?.reason.isEmpty == false)

        navigation.showsPage = true
        Self.settle { projectsField() != nil }
        #expect(projectsField() != nil)
        #expect(waiting()?.text == "ENG, OPS")
        // Leaving again without a change saves nothing and loses nothing.
        let attempts = navigation.attempts.count
        navigation.showsPage = false
        Self.settle { projectsField() == nil }
        #expect(navigation.attempts.count == attempts)
        #expect(waiting()?.text == "ENG, OPS")
    }

    @Test("An earlier change that is not finished shows by itself, and stays until it is finished")
    func unfinishedChange() throws {
        let container = try ModelContainer(
            for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        Self.retained.append(container)
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("workspace-capability-page-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        // Its folder is not there, so ASTRA cannot write the copy it owes.
        let workspace = Workspace(name: "Example reports", primaryPath: scratch.appendingPathComponent("gone").path)
        container.mainContext.insert(workspace)
        let receipt = PluginOperationReceipt(kind: .configure, pluginIDs: ["jira-workflow"], workspaceIDs: [workspace.id])
        container.mainContext.insert(receipt)
        try container.mainContext.save()
        let rows = WorkspaceShellCapabilityRows()
        rows.show(WorkspaceCapabilityFacts(items: []), for: workspace)
        let recovery = PluginStateRecoveryList(isForPages: true, service: CapabilityCatalogActionService(
            library: CapabilityLibrary(directory: scratch.appendingPathComponent("Capabilities", isDirectory: true)),
            sourceStore: PluginSourceStore(root: scratch.appendingPathComponent("Sources", isDirectory: true))
        ))
        let state = WorkspaceCapabilityPageState(recovery: recovery)
        let (window, _) = Self.show(
            Window(workspace: workspace, rows: rows, connection: UUID(), navigation: Navigation(), state: state), container
        )
        defer { Self.close(window) }

        // Nobody pressed anything on this page.
        Self.settle { !recovery.items.isEmpty }
        let item = try #require(recovery.items.first)
        #expect(item.id == receipt.id)
        state.changes.run("row", save: { throw PluginOperationProblem.savedRecoveryPending(receipt.id) }, show: {})

        #expect(!recovery.finish(item))
        Self.settle { state.recoveryError != nil }
        #expect(state.recoveryError?.isEmpty == false)
        #expect(state.changes.messages["row"] != nil)
        #expect(recovery.items == [item])

        workspace.primaryPath = ""
        try container.mainContext.save()
        // Another suite can hold the lock of the library for a moment.
        Self.settle { recovery.finish(item) }
        Self.settle { state.changes.messages["row"] == nil }
        #expect(recovery.items.isEmpty)
        #expect(state.changes.messages["row"] == nil)
        #expect(state.recoveryError == nil)
    }

    // MARK: The window

    private static func show(_ view: Window, _ container: ModelContainer) -> (NSWindow, NSView) {
        let host = NSHostingView(rootView: view.modelContainer(container))
        host.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 800, height: 600),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        return (window, host)
    }

    private static func close(_ window: NSWindow) {
        window.makeFirstResponder(nil)
        window.contentView = nil
        window.close()
    }

    /// Turns the run loop until `done`, counting turns and not seconds.
    private static func settle(until done: () -> Bool) {
        for _ in 0..<200 {
            if done() { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
    }

    private static func field(holding text: String, in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable, field.stringValue == text { return field }
        for subview in view.subviews {
            if let found = field(holding: text, in: subview) { return found }
        }
        return nil
    }
}
