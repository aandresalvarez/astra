import AppKit
import SwiftData
import SwiftUI
import Testing
import ASTRAModels
@testable import ASTRA

/// The pages of routines in a window that nobody sees. No pointer and no other
/// window is touched.
@Suite("Pages of routines in a window", .serialized)
@MainActor
struct RoutinePagesHostedTests {
    @MainActor
    private struct Stage {
        let fixture: RoutinePagesFixture
        let state = RoutinePagesState()
        let window: NSWindow
        let host: NSView

        init(_ fixture: RoutinePagesFixture, isDark: Bool = false, isArchived: Bool = false) throws {
            self.fixture = fixture
            let rows = WorkspaceShellCapabilityRows()
            // Loaded, so the page does not read the library of this Mac.
            rows[fixture.workspace] = []
            let settings = AppSettingsSnapshotStore(
                defaults: InMemoryDefaults(), notificationCenter: NotificationCenter(), observesDefaultsChanges: false
            )
            let pages = RoutinePages(
                workspace: fixture.workspace, state: state, capabilityRows: rows, actions: RoutinePageActions()
            )
            host = NSHostingView(rootView: pages
                .environment(\.isWorkspaceArchived, isArchived)
                .environmentObject(settings)
                .modelContainer(fixture.container))
            host.frame = NSRect(x: 0, y: 0, width: 900, height: 900)
            window = NSWindow(
                contentRect: NSRect(x: -10_000, y: -10_000, width: 900, height: 900), styleMask: [.borderless],
                backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            window.contentView = host
            window.orderBack(nil)
        }

        func close() {
            window.makeFirstResponder(nil)
            window.contentView = nil
            window.close()
        }

        /// The field with the request.
        var request: NSTextView? { all(NSTextView.self).first { !$0.isFieldEditor } }
        var switches: [NSSwitch] { all(NSSwitch.self) }

        private func all<View: NSView>(_ type: View.Type) -> [View] {
            func search(_ view: NSView) -> [View] {
                (view as? View).map { [$0] } ?? view.subviews.flatMap(search)
            }
            return search(host)
        }

        private func turnRunLoop() { RunLoop.current.run(until: Date().addingTimeInterval(0.001)) }

        /// Gives the views and the tasks turns until `done`, and counts them:
        /// not the seconds.
        func settle(until done: () -> Bool = { false }, turns: Int = 1_000) async throws {
            for _ in 0..<turns {
                if done() { return }
                turnRunLoop()
                try await Task.sleep(for: .milliseconds(1))
            }
        }
    }

    @Test("Each of the three pages opens, in light and dark", arguments: [false, true])
    func pages(isDark: Bool) async throws {
        let fixture = try RoutinePagesFixture()
        let routine = try fixture.routine("Morning check", request: "List the open requests.")
        routine.conversationContext = "What was said"
        routine.routineDescription = "An older note"
        try fixture.routine("Weekly summary")
        let stage = try Stage(fixture, isDark: isDark)
        defer { stage.close() }
        let id = fixture.workspace.id

        try await stage.settle(turns: 30)
        #expect(stage.request == nil)
        #expect(stage.host.fittingSize.height > 0)

        stage.state.showRoutine(routine.id, in: id)
        try await stage.settle(until: { stage.request != nil })
        #expect(stage.request?.string == "List the open requests.")
        #expect(stage.request?.isEditable == true)

        stage.state.showNew(in: id)
        try await stage.settle(until: { stage.request?.string.isEmpty == true })
        #expect(stage.request?.string.isEmpty == true)
        #expect(stage.request?.isEditable == true)
    }

    @Test("What is typed for a new routine is there after a look at the list")
    func draftReturns() async throws {
        let fixture = try RoutinePagesFixture()
        let stage = try Stage(fixture)
        defer { stage.close() }
        let id = fixture.workspace.id
        stage.state.showNew(in: id)
        try await stage.settle(until: { stage.request != nil })
        let field = try #require(stage.request)
        #expect(stage.window.makeFirstResponder(field))
        field.insertText("List the open requests.", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await stage.settle(until: { stage.state.draft(in: id)?.canSave == true })
        #expect(stage.state.draft(in: id)?.request == "List the open requests.")

        stage.state.showList(in: id)
        try await stage.settle(until: { stage.request == nil })
        #expect(stage.request == nil)
        stage.state.showNew(in: id)
        try await stage.settle(until: { stage.request?.string.isEmpty == false })
        #expect(stage.request?.string == "List the open requests.")
    }

    @Test("In an archived workspace a routine can be read, and nothing changes it")
    func archived() async throws {
        let fixture = try RoutinePagesFixture()
        let routine = try fixture.routine("Morning check")
        fixture.workspace.archivedAt = Date()
        let stage = try Stage(fixture, isArchived: true)
        defer { stage.close() }
        try await stage.settle(turns: 30)
        #expect(stage.switches.isEmpty)
        stage.state.showRoutine(routine.id, in: fixture.workspace.id)
        try await stage.settle(until: { stage.request != nil })
        #expect(stage.request?.string == "List the open requests.")
        #expect(stage.request?.isEditable == false)
        #expect(stage.switches.isEmpty)
    }

    @Test("The page of a routine with a template has the text of its runs", arguments: [false, true])
    func template(isArchived: Bool) async throws {
        let fixture = try RoutinePagesFixture()
        let routine = try fixture.templateRoutine()
        if isArchived { fixture.workspace.archivedAt = Date() }
        let stage = try Stage(fixture, isArchived: isArchived)
        defer { stage.close() }
        stage.state.showRoutine(routine.id, in: fixture.workspace.id)
        try await stage.settle(until: { stage.request != nil })
        #expect(stage.request?.string == routine.requestText)
    }

    @Test("A routine that is removed elsewhere leaves its page")
    func goneRoutine() async throws {
        let fixture = try RoutinePagesFixture()
        let routine = try fixture.routine("Morning check")
        let stage = try Stage(fixture)
        defer { stage.close() }
        let id = fixture.workspace.id
        stage.state.showRoutine(routine.id, in: id)
        try await stage.settle(until: { stage.request != nil })
        #expect(stage.request != nil)
        fixture.context.delete(routine)
        try fixture.context.save()
        try await stage.settle(until: { stage.state.route(in: id) == .list && stage.request == nil })
        #expect(stage.state.route(in: id) == .list)
        #expect(stage.request == nil)
    }

    @Test("Undo in the request reaches the text that is saved")
    func undo() throws {
        let editor = try TextEditorUndoFixture(text: "List the requests.") { text, _ in
            RoutineRequestEditor(label: "Request", hint: "", text: text)
        }
        defer { editor.tearDown() }
        editor.type(" Then sort them.", at: 18)
        #expect(editor.model.text == "List the requests. Then sort them.")
        editor.undoEverything()
        #expect(editor.model.text == "List the requests.")
        editor.redoEverything()
        #expect(editor.model.text == "List the requests. Then sort them.")
    }
}
