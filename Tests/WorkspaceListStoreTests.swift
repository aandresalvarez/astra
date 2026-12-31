import AppKit
import Foundation
import Observation
import SwiftData
import SwiftUI
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// `ContentView` is the whole window. What it reads in its body must not move
/// for each piece of a streamed answer.
@Suite("Workspace list of the window", .serialized)
@MainActor
struct WorkspaceListStoreTests {
    /// Retained for the process: SwiftUI and SwiftData observers can outlive a
    /// hosted view, and one that outlives its container traps in a later suite.
    private static var retained: [AnyObject] = []

    private func makeContainer(_ names: [String]) throws -> ModelContainer {
        let container = try ModelContainer(
            for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        Self.retained.append(container)
        for name in names { container.mainContext.insert(Workspace(name: name, primaryPath: "")) }
        try container.mainContext.save()
        return container
    }

    /// Waits by turns, not by the clock: a busy machine takes longer for each.
    private func settle(until predicate: () -> Bool = { false }, turns: Int = 400) async throws {
        for _ in 0..<turns where !predicate() {
            RunLoop.current.run(until: Date().addingTimeInterval(0.002))
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    // MARK: - The window

    @Test("A streamed answer does not run a window that holds the list and the open task")
    func streamedAnswerDoesNotRunTheWindow() async throws {
        let container = try makeContainer(["Example B", "Example A"])
        let context = container.mainContext
        let workspace = try #require(try context.fetch(FetchDescriptor<Workspace>()).first)
        let open = AgentTask(title: "Example task", goal: "example", workspace: workspace)
        let other = AgentTask(title: "Another task", goal: "example", workspace: workspace)
        context.insert(open)
        context.insert(other)
        try context.save()

        let store = WorkspaceListStore()
        let counter = Counter()
        let host = NSHostingView(rootView: WindowProbe(store: store, task: open, counter: counter).modelContainer(container))
        host.frame = NSRect(x: 0, y: 0, width: 200, height: 100)
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 200, height: 100),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        Self.retained += [host, window]
        defer { window.orderOut(nil) }
        try await settle(until: { counter.passes > 0 })
        #expect(counter.firstNames == ["Example A", "Example B"])
        try await settle(turns: 20)

        let passes = counter.passes, fetches = store.fetchCountForTesting, writes = 50
        for index in 0..<writes {
            let task = index.isMultiple(of: 2) ? open : other
            task.updatedAt = Date().addingTimeInterval(Double(index))
            context.insert(TaskEvent(task: task, eventType: TaskEventTypes.Conversation.agentResponse, payload: "piece \(index)"))
            try context.save()
            try await settle(turns: 3)
        }
        try await settle(turns: 40)
        // The query ran the window once for each write. Other suites in the same
        // process can run a hosted view once or twice for reasons of their own.
        #expect(counter.passes - passes < writes / 5)
        // The shelves still hear about the open task.
        #expect(counter.canvasChanges > 0)
        if #available(macOS 15, *) { #expect(store.fetchCountForTesting == fetches) }

        // The probe does run when the list changes.
        let settled = counter.passes
        context.insert(Workspace(name: "Example C", primaryPath: ""))
        try context.save()
        try await settle(until: { counter.names.count == 3 })
        #expect(counter.passes > settled)
        #expect(counter.names == ["Example A", "Example B", "Example C"])
    }

    @Test("ContentView reads neither a query nor the fields of a streaming task in its body")
    func contentViewUsesTheStoreAndTheObserver() throws {
        let file = try TestRepositoryRoot.resolve().appendingPathComponent("Astra/Views/ContentView.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        let start = try #require(source.range(of: "\nstruct ContentView: View {"))
        let end = try #require(source.range(of: "\n}\n", range: start.upperBound..<source.endIndex))
        let view = source[start.lowerBound..<end.lowerBound]
        // Any query here is a cost for each write of a related row, not only this one.
        #expect(!view.split(separator: "\n").contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("@Query") })
        #expect(!view.contains("TaskCanvasRefreshSignature("))
        #expect(view.contains("SelectedTaskCanvasObserver(task: selectedTask,"))
        #expect(view.contains("WorkspaceListLegacySignal(store: workspaceList)"))
    }

    @Test("The observer does not read a task that was deleted while it still holds it")
    func observerIgnoresADeletedTask() throws {
        let context = try makeContainer([]).mainContext
        let task = AgentTask(title: "Example task", goal: "example")
        context.insert(task)
        try context.save()
        #expect(SelectedTaskCanvasObserver.signature(of: task) == TaskCanvasRefreshSignature(task: task))
        #expect(SelectedTaskCanvasObserver.signature(of: task) != .none)

        context.delete(task)
        #expect(SelectedTaskCanvasObserver.signature(of: task) == .none)
        try context.save()
        #expect(SelectedTaskCanvasObserver.signature(of: task) == .none)
        #expect(SelectedTaskCanvasObserver.signature(of: nil) == .none)
    }

    @Test("The content of a shelf is forgotten for another task, not for each piece of an answer")
    func shelfContentStartsOverForAnotherTask() throws {
        let context = try makeContainer([]).mainContext
        let tasks = (0..<2).map { AgentTask(title: "Example \($0)", goal: "example") }
        for task in tasks { context.insert(task) }
        try context.save()
        let first = tasks[0].persistentModelID, second = tasks[1].persistentModelID

        var owner = ShelfContentOwner()
        // A mutating call cannot run inside the macro.
        func startsOver(_ task: PersistentIdentifier?, hasFolder: Bool = true) -> Bool {
            owner.startsOver(for: task, hasFolder: hasFolder)
        }
        #expect(startsOver(first))
        #expect(!startsOver(first))
        #expect(startsOver(second))
        #expect(startsOver(first))
        // Nothing answers later for a task without a folder.
        #expect(startsOver(first, hasFolder: false))
        // Closed and opened again.
        #expect(startsOver(nil, hasFolder: false))
        #expect(startsOver(first))
    }

    // MARK: - The store

    @Test("Added, renamed and removed workspaces are published, saved or not")
    func publishesMembershipAndOrder() async throws {
        let context = try makeContainer(["B", "A"]).mainContext
        let store = WorkspaceListStore()
        func names() -> [String] { store.workspaces(in: context).map(\.name) }
        #expect(names() == ["A", "B"])

        var changed = observe(store, context)
        let added = Workspace(name: "C", primaryPath: "")
        context.insert(added)
        try context.save()
        // A reader in the same turn as the save already has it.
        #expect(names() == ["A", "B", "C"])
        try await settle(until: { changed.value })
        #expect(changed.value)

        // Unsaved, as while a person types the name.
        changed = observe(store, context)
        added.name = "0"
        try await settle(until: { changed.value })
        #expect(changed.value)
        #expect(names() == ["0", "A", "B"])
        try context.save()

        changed = observe(store, context)
        context.delete(added)
        #expect(names() == ["A", "B"])
        try context.save()
        #expect(names() == ["A", "B"])
        try await settle(until: { changed.value })
        #expect(changed.value)
    }

    @Test("A write that leaves the list as it was is not published")
    func ignoresOtherWrites() async throws {
        let context = try makeContainer(["A", "B"]).mainContext
        let store = WorkspaceListStore()
        let workspace = try #require(store.workspaces(in: context).first)
        let changed = observe(store, context)

        workspace.instructions = "Example"
        workspace.updatedAt = Date()
        context.insert(AgentTask(title: "Example", goal: "example", workspace: workspace))
        try context.save()
        try await settle(turns: 40)
        #expect(!changed.value)
        #expect(store.workspaces(in: context).map(\.name) == ["A", "B"])
    }

    @Test("Another context's saves reach the list")
    func followsOtherContexts() async throws {
        let container = try makeContainer(["A", "B"])
        let context = container.mainContext
        let store = WorkspaceListStore()
        func names() -> [String] { store.workspaces(in: context).map(\.name) }
        #expect(names() == ["A", "B"])

        let writer = ModelContext(container)
        writer.insert(Workspace(name: "C", primaryPath: ""))
        try writer.save()
        try await settle(until: { names().count == 3 })
        #expect(names() == ["A", "B", "C"])

        let first = try #require(try writer.fetch(FetchDescriptor<Workspace>(sortBy: [SortDescriptor(\.name)])).first)
        first.name = "Z"
        try writer.save()
        try await settle(until: { names().last == "Z" })
        #expect(names() == ["B", "C", "Z"])

        writer.delete(first)
        try writer.save()
        try await settle(until: { names().count == 2 })
        #expect(names() == ["B", "C"])
    }

    @Test("Another store is read at once and the old one is no longer followed")
    func followsTheContextItIsAskedFor() async throws {
        let old = try makeContainer(["Old"]).mainContext
        let new = try makeContainer(["New"]).mainContext
        let store = WorkspaceListStore()
        #expect(store.workspaces(in: old).map(\.name) == ["Old"])
        #expect(store.workspaces(in: new).map(\.name) == ["New"])
        let changed = observe(store, new), fetches = store.fetchCountForTesting
        old.insert(Workspace(name: "Older", primaryPath: ""))
        try old.save()
        try await settle(turns: 40)
        #expect(!changed.value)
        #expect(store.fetchCountForTesting == fetches)
    }

    private func observe(_ store: WorkspaceListStore, _ context: ModelContext) -> Flag {
        let flag = Flag()
        withObservationTracking { _ = store.workspaces(in: context) } onChange: {
            MainActor.assumeIsolated { flag.value = true }
        }
        return flag
    }
}

@MainActor
private final class Flag {
    var value = false
}

@MainActor
private final class Counter {
    var passes = 0
    var canvasChanges = 0
    var names: [String] = []
    var firstNames: [String]?
}

/// The parts of `ContentView` that read the store and the open task.
private struct WindowProbe: View {
    @Environment(\.modelContext) private var modelContext
    let store: WorkspaceListStore
    let task: AgentTask
    let counter: Counter

    var body: some View {
        let _ = {
            counter.passes += 1
            counter.names = store.workspaces(in: modelContext).map(\.name)
            if counter.firstNames == nil { counter.firstNames = counter.names }
        }()
        Color.clear
            .background { WorkspaceListLegacySignal(store: store) }
            .background { SelectedTaskCanvasObserver(task: task) { counter.canvasChanges += 1 } }
    }
}
