import AppKit
import SwiftData
import SwiftUI
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRAPersistence
@testable import ASTRA

/// The pages of a new capability, of a change and of a file, in a window that
/// nobody sees. No pointer and no other window is touched.
@MainActor
@Suite("Page of a new capability in a window", .serialized)
struct CapabilityNewPageHostedTests {
    private typealias Fixture = CapabilityPagesFixture
    private static var retained: [ModelContainer] = []

    @MainActor
    private struct Stage {
        let window: NSWindow
        let host: NSView
        let state = CapabilityPagesState()

        init(
            _ appearance: NSAppearance.Name = .aqua, actions: CapabilityPageActions? = nil,
            directory: CapabilityDirectory? = nil
        ) throws {
            let container = try ModelContainer(
                for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
            )
            CapabilityNewPageHostedTests.retained.append(container)
            let directory = directory ?? CapabilityDirectory(entries: [Fixture.entry()], isLoaded: true)
            let root = AllCapabilitiesPages(state: state, actions: actions ?? CapabilityPageActions())
                .environment(directory).modelContainer(container)
            host = NSHostingView(rootView: root)
            host.frame = NSRect(x: 0, y: 0, width: 900, height: 900)
            window = NSWindow(
                contentRect: NSRect(x: -10_000, y: -10_000, width: 900, height: 900), styleMask: [.borderless],
                backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            window.contentView = host
            window.orderBack(nil)
        }

        func close() {
            window.makeFirstResponder(nil)
            window.contentView = nil
            window.close()
        }

        func all<Found: NSView>(_ type: Found.Type) -> [Found] { Self.all(type, in: host) }

        private static func all<Found: NSView>(_ type: Found.Type, in view: NSView) -> [Found] {
            (view as? Found).map { [$0] } ?? view.subviews.flatMap { all(type, in: $0) }
        }

        /// The fields of one line. The text of tasks is not one of them.
        var fields: Int { all(NSTextField.self).filter(\.isEditable).count }

        var editor: CapabilityNewNSTextView? { all(CapabilityNewNSTextView.self).first }
    }

    /// Gives the views and the tasks turns until `done`, and counts them: not
    /// the seconds.
    private static func settle(until done: () -> Bool) async throws {
        for _ in 0..<2_000 {
            if done() { return }
            turnRunLoop()
            try await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("It did not happen.")
    }

    private static func turnRunLoop() { RunLoop.current.run(until: Date().addingTimeInterval(0.001)) }

    @Test("The page has a field for the text, in light and in dark", arguments: [NSAppearance.Name.aqua, .darkAqua])
    func opens(_ appearance: NSAppearance.Name) async throws {
        let stage = try Stage(appearance)
        defer { stage.close() }
        let edit = CapabilityRoute.edit("example-notes")
        for route in [CapabilityRoute.new(startsWithServer: false), .new(startsWithServer: true), edit] {
            stage.state.show(route)
            let model = stage.state.form(at: route, editing: route == edit ? Fixture.package() : nil)
            model.change { $0.instructions = "Text of \(route)" }
            try await Self.settle { stage.editor?.string == "Text of \(route)" }
            #expect(stage.editor?.isEditable == true)
        }
    }

    @Test("Every answer to what it needs opens, and the text stays")
    func needs() async throws {
        let stage = try Stage()
        defer { stage.close() }
        let route = CapabilityRoute.new(startsWithServer: false)
        stage.state.show(route)
        let model = stage.state.form(at: route)
        model.change { $0.instructions = "Count them." }
        // Name and line, and the field of a program or of a server.
        for (need, fields) in [(CapabilityFormNeed.program, 3), (.account, 2), (.server, 3), (.nothing, 2)] {
            model.change { $0.need = need }
            try await Self.settle { stage.fields == fields }
            #expect(stage.editor?.string == "Count them.")
        }
    }

    @Test("What is typed is there again after a look at another page")
    func comesBack() async throws {
        let stage = try Stage()
        defer { stage.close() }
        let route = CapabilityRoute.new(startsWithServer: false)
        stage.state.show(route)
        try await Self.settle { stage.editor != nil }
        let editor = try #require(stage.editor)
        #expect(stage.window.makeFirstResponder(editor))
        editor.insertText("Count the files.", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(stage.state.form(at: route).form.instructions == "Count the files.")

        stage.state.show(.list)
        try await Self.settle { stage.editor == nil }
        stage.state.show(route)
        try await Self.settle { stage.editor?.string == "Count the files." }
        stage.state.cancelForm(at: route)
        stage.state.show(route)
        try await Self.settle { stage.editor?.string.isEmpty == true }
    }

    /// What the disk has. The list reads it off the main actor.
    private final class Disk: @unchecked Sendable {
        private let lock = NSLock()
        private var packages: [PluginPackage]

        init(_ packages: [PluginPackage]) { self.packages = packages }

        var catalog: CapabilityDirectoryCatalog {
            lock.lock(); defer { lock.unlock() }
            return CapabilityDirectoryCatalog(packages: packages)
        }

        func set(_ packages: [PluginPackage]) {
            lock.lock(); defer { lock.unlock() }
            self.packages = packages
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

    @Test("The page of a change stays with its text when the capability is changed or removed elsewhere")
    func changedAndRemovedElsewhere() async throws {
        let disk = Disk([Fixture.package()])
        let directory = try await Self.directory(disk)
        let stage = try Stage(directory: directory)
        defer { stage.close() }
        let route = CapabilityRoute.edit("example-notes")
        stage.state.show(route)
        try await Self.settle { stage.editor != nil }
        let editor = try #require(stage.editor)
        let model = stage.state.form(at: route)
        model.change { $0.line = "Mine"; $0.instructions = "Count them." }
        try await Self.settle { stage.editor?.string == "Count them." }

        var theirs = Fixture.package()
        theirs.version = "2.2"
        theirs.description = "Theirs"
        disk.set([theirs])
        directory.reload()
        try await Self.settle { model.conflict == .changed }

        disk.set([])
        directory.reload()
        try await Self.settle { model.conflict == .removed }
        for _ in 0..<20 { Self.turnRunLoop() }
        #expect(directory.entry("example-notes") == nil)
        #expect(stage.editor === editor, "the same field, so the cursor and Undo stay too")
        #expect(editor.string == "Count them." && model.form.line == "Mine")
    }

    @Test("A long text makes the field taller, not a small box that scrolls")
    func growsWithItsText() async throws {
        let stage = try Stage()
        defer { stage.close() }
        let route = CapabilityRoute.new(startsWithServer: false)
        stage.state.show(route)
        try await Self.settle { (stage.editor?.frame.height ?? 0) > 0 }
        let before = try #require(stage.editor).frame.height
        let long = (1...80).map { "Line \($0)" }.joined(separator: "\n")
        stage.state.form(at: route).change { $0.instructions = long }
        try await Self.settle { (stage.editor?.frame.height ?? 0) > before * 4 }
    }

    @Test("The cursor goes to the text when ASTRA starts to write it")
    func cursorForTheDraft() async throws {
        var actions = CapabilityPageActions()
        actions.formTools = CapabilityNewTools(findWriter: { { _ in
            try await Task.sleep(for: .seconds(600))
            return "Late."
        } })
        let stage = try Stage(actions: actions)
        defer { stage.close() }
        let route = CapabilityRoute.new(startsWithServer: false)
        stage.state.show(route)
        try await Self.settle { stage.editor != nil }
        let model = stage.state.form(at: route)
        model.change { $0.line = "Check the files" }
        try await Self.settle { model.offersDraft }
        model.writeDraft()
        try await Self.settle { stage.editor.map { stage.window.firstResponder === $0 } == true }
        model.stop()
    }

    @Test("A file has its page, also one that cannot be added", arguments: [NSAppearance.Name.aqua, .darkAqua])
    func file(_ appearance: NSAppearance.Name) async throws {
        let stage = try Stage(appearance)
        defer { stage.close() }
        let blocker = CapabilityPackageValidationIssue(
            severity: .blocker, code: .unsafeLocalTool, title: "Unsafe tool", message: "It does too much.", component: nil
        )
        for issues in [[], [blocker]] {
            stage.state.review(CapabilityFilePreview(
                report: CapabilityPackageValidationReport(package: Fixture.package(), issues: issues), installed: []
            ))
            let visit = stage.state.visit
            for _ in 0..<20 { Self.turnRunLoop() }
            #expect(stage.state.route == .file && stage.state.visit == visit)
            #expect(stage.host.fittingSize.width > 0)
        }
    }
}
