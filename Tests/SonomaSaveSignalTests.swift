import AppKit
import Foundation
import SwiftData
import SwiftUI
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// The query that stands in for `ModelContext.didSave` on macOS 14, shown here
/// on every system.
@Suite("Changes of rows where a save is not announced")
@MainActor
struct SonomaSaveSignalTests {
    private final class Calls { var count = 0 }

    /// A query and the timers of its store can outlive the view in a test.
    private enum Lifetime {
        static var kept: [AnyObject] = []
    }

    private func settle(until predicate: () -> Bool, turns: Int = 600) async {
        for _ in 0..<turns {
            if predicate() { return }
            _ = await MainActor.run {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    @Test("A new row and a deleted one are noticed")
    func rows() async throws {
        let container = try ModelContainer(
            for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        context.insert(AgentTask(title: "First", goal: "Example"))
        try context.save()

        let calls = Calls()
        let host = NSHostingView(rootView: QueryChangeSignal<AgentTask> { calls.count += 1 }.modelContainer(container))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.contentView = host
        Lifetime.kept += [container, host, window]
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        host.layoutSubtreeIfNeeded()
        await settle { calls.count > 0 }
        try #require(calls.count > 0)

        var before = calls.count
        let second = AgentTask(title: "Second", goal: "Example")
        context.insert(second)
        try context.save()
        await settle { calls.count > before }
        #expect(calls.count > before)

        before = calls.count
        context.delete(second)
        try context.save()
        await settle { calls.count > before }
        #expect(calls.count > before)
    }
}
