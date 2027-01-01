import AppKit
import SwiftData
import SwiftUI
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// The same checks run on macOS 15, where a view hears less from a relationship
/// and more from a query.
@Suite("Routines that come and go, and what the header asks the store", .serialized)
@MainActor
struct WorkspaceRoutinesWatchTests {
    @MainActor
    private final class Shown {
        var changes = 0
        var routines = 0
    }

    private struct Page: View {
        let workspace: Workspace
        let shown: Shown
        @State private var changes = 0

        var body: some View {
            let _ = {
                shown.changes = changes
                shown.routines = workspace.schedules.filter(\.isLive).count
            }()
            Color.clear.background { WorkspaceRoutinesWatch(workspace: workspace, changes: $changes) }
        }
    }

    /// Retained for the process: a view with a query that outlives its
    /// container traps in a later suite.
    private static var retained: [ModelContainer] = []

    private func turnRunLoop() { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }

    private func settle(until isDone: () -> Bool = { false }, turns: Int = 600) async throws {
        for _ in 0..<turns {
            if isDone() { return }
            turnRunLoop()
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    @Test("A page is told about the first routine and when the last one is gone")
    func firstAndLast() async throws {
        let container = try ModelContainer(
            for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        Self.retained.append(container)
        let context = container.mainContext
        let workspace = Workspace(name: "Example reports", primaryPath: "")
        let other = Workspace(name: "Example site", primaryPath: "")
        context.insert(workspace)
        context.insert(other)
        try context.save()

        let shown = Shown()
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 200, height: 100),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Page(workspace: workspace, shown: shown).modelContainer(container))
        window.orderBack(nil)
        defer {
            window.contentView = nil
            window.close()
        }
        try await settle(turns: 20)
        #expect(shown.changes == 0)

        let first = TaskSchedule(name: "Morning check", goal: "Example", workspace: workspace)
        context.insert(first)
        try context.save()
        try await settle(until: { shown.routines == 1 && shown.changes > 0 })
        #expect(shown.routines == 1)
        #expect(shown.changes == 1)

        // Neither a task nor the routine of another workspace.
        context.insert(AgentTask(title: "Example task", goal: "Example", workspace: workspace))
        context.insert(TaskSchedule(name: "Evening check", goal: "Example", workspace: other))
        try context.save()
        try await settle(turns: 20)
        #expect(shown.changes == 1)

        context.delete(first)
        try context.save()
        try await settle(until: { shown.routines == 0 && shown.changes > 1 })
        #expect(shown.routines == 0)
        #expect(shown.changes == 2)
    }

    /// Up to macOS 15 such a query runs the view for each piece of a streamed
    /// answer, and no other system shows it.
    @Test("What stays on screen beside an open task has no query of its own", arguments: [
        "WorkspaceShellHeader", "WorkspaceBarContainerView"
    ])
    func noQuery(file: String) throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appending(path: "Astra/Views/Navigation/\(file).swift"), encoding: .utf8
        )
        #expect(!source.contains("@Query"))
        #expect(!source.contains("Query("))
    }

    @Test("The model counts the apps of each workspace")
    func apps() {
        let reports = UUID(), site = UUID()
        func app(_ name: String, in workspace: UUID) -> WorkspaceApp {
            WorkspaceApp(
                workspaceID: workspace, logicalID: name.lowercased(), name: name,
                manifestRelativePath: "manifest.json", appDirectoryRelativePath: "app", manifestDigest: "digest"
            )
        }
        let model = WorkspaceBarActivityModel()
        #expect(model.appCount(in: reports) == 0)
        model.setApps(WorkspaceBarActivityModel.appCounts(of: [
            app("Cases", in: reports), app("Inventory", in: reports), app("Pages", in: site)
        ]))
        #expect(model.appCount(in: reports) == 2)
        #expect(model.appCount(in: site) == 1)
        #expect(model.workspacesWithApps == [reports, site])
        model.setApps([:])
        #expect(model.workspacesWithApps.isEmpty)
    }
}
