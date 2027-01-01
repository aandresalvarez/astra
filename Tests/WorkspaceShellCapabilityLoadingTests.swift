import AppKit
import SwiftData
import SwiftUI
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// The capabilities of the selected workspace in a real window: the header
/// loads them, and it stays on screen when the person changes workspace.
@Suite("Workspace shell capability loading", .serialized)
@MainActor
struct WorkspaceShellCapabilityLoadingTests {
    /// Retained for the process: a view with a query that outlives its
    /// container traps in a later suite.
    private static var retained: [ModelContainer] = []

    /// The fault behind this test needs a running app: SwiftUI drops a change of
    /// an id that already changed twice in the same frame, and a test process
    /// has no frames. So this checks that each workspace gets its rows, and not
    /// that a dropped change does no harm.
    @Test("Capabilities load at each change of workspace")
    func capabilitiesLoadAtEachChangeOfWorkspace() async throws {
        let (container, workspaces) = try makeStore()
        let rows = WorkspaceShellCapabilityRows()
        let selection = Selection(workspaces[0])
        let window = show(LoaderHost(selection: selection, rows: rows), container)
        defer { close(window) }

        var missed: [Int] = []
        for change in 0..<6 {
            let workspace = workspaces[change % 2]
            selection.workspace = workspace
            if try await !eventually({ rows[workspace] != nil }) { missed.append(change) }
        }
        #expect(missed.isEmpty)
    }

    /// The center is the test's own: other tests change approvals and packages
    /// at the same time, and the one of the app tells everybody.
    @Test("A change of the approvals or of the packages reads the catalog of the open workspace again, once")
    func catalogIsReadAgain() async throws {
        let (container, workspaces) = try makeStore()
        let rows = WorkspaceShellCapabilityRows()
        let selection = Selection(workspaces[0])
        let reads = ReadCount(), center = NotificationCenter()
        let window = show(
            LoaderHost(selection: selection, rows: rows, reads: reads, notifications: center), container
        )
        defer { close(window) }
        #expect(try await eventually { rows[workspaces[0]] != nil })
        #expect(reads.value == 1)

        center.post(name: .capabilityApprovalsChanged, object: nil)
        #expect(try await eventually { reads.value == 2 })
        center.post(name: .capabilityPackagesChanged, object: nil)
        #expect(try await eventually { reads.value == 3 })

        // The read of another workspace comes after any that is still to come
        // for this one, so a second read for one change shows in the number.
        selection.workspace = workspaces[1]
        #expect(try await eventually { rows[workspaces[1]] != nil })
        #expect(reads.value == 4)
        // Without a center of its own the loader listens where the app posts.
        #expect(WorkspaceCapabilityFactsLoader(workspace: workspaces[0], rows: rows).notifications === NotificationCenter.default)
    }

    private func makeStore() throws -> (ModelContainer, [Workspace]) {
        let container = try ModelContainer(
            for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        Self.retained.append(container)
        let context = container.mainContext
        let workspaces = ["Example reports", "Example notes"].map { Workspace(name: $0, primaryPath: "") }
        workspaces.forEach(context.insert)
        try context.save()
        return (container, workspaces)
    }

    private func show(_ view: LoaderHost, _ container: ModelContainer) -> NSWindow {
        let host = NSHostingView(rootView: view.modelContainer(container))
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 200)
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 300, height: 200),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        return window
    }

    private func close(_ window: NSWindow) {
        window.contentView = nil
        window.close()
    }

    private func eventually(_ condition: () -> Bool) async throws -> Bool {
        for _ in 0..<1_000 where !condition() {
            turnRunLoop()
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        return condition()
    }

    private func turnRunLoop() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.005))
    }
}

@MainActor
@Observable
private final class Selection {
    var workspace: Workspace

    init(_ workspace: Workspace) { self.workspace = workspace }
}

/// How often the catalog was read. The loader reads it off the main actor.
private final class ReadCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}

private struct LoaderHost: View {
    let selection: Selection
    let rows: WorkspaceShellCapabilityRows
    var reads = ReadCount()
    var notifications = NotificationCenter()

    var body: some View {
        let workspace = selection.workspace
        Color.clear.modifier(WorkspaceCapabilityFactsLoader(
            workspace: workspace,
            rows: rows,
            // Not the library of this Mac.
            readCatalog: { [reads] _ in
                reads.add()
                return ApprovedCapabilitiesSnapshot(packages: [], records: [], packPolicy: .empty)
            },
            notifications: notifications
        ))
    }
}
