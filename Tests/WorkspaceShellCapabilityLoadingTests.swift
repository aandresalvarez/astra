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
        let container = try ModelContainer(
            for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        Self.retained.append(container)
        let context = container.mainContext
        let workspaces = ["Example reports", "Example notes"].map { Workspace(name: $0, primaryPath: "") }
        workspaces.forEach(context.insert)
        try context.save()

        let rows = WorkspaceShellCapabilityRows()
        let selection = Selection(workspaces[0])
        let host = NSHostingView(rootView: LoaderHost(selection: selection, rows: rows).modelContainer(container))
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 200)
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 300, height: 200),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer {
            window.contentView = nil
            window.close()
        }

        var missed: [Int] = []
        for change in 0..<6 {
            let workspace = workspaces[change % 2]
            selection.workspace = workspace
            for _ in 0..<200 where rows[workspace] == nil {
                turnRunLoop()
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            if rows[workspace] == nil { missed.append(change) }
        }
        #expect(missed.isEmpty)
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

private struct LoaderHost: View {
    let selection: Selection
    let rows: WorkspaceShellCapabilityRows

    var body: some View {
        let workspace = selection.workspace
        Color.clear.modifier(WorkspaceCapabilityRowsLoader(
            workspace: workspace,
            // Not the library of this Mac.
            readCatalog: { _ in
                ApprovedCapabilitiesSnapshot(packages: [], records: [], packPolicy: .empty)
            },
            rows: Bindable(rows)[dynamicMember: \.[workspace]]
        ))
    }
}
