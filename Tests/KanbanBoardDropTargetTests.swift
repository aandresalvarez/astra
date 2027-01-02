import AppKit
import ASTRAModels
import ASTRAPersistence
import SwiftData
import SwiftUI
import Testing
@testable import ASTRA

/// Drags real cards across the real board. The tray with the trash sits outside
/// the horizontal scroll view that holds the columns, so nothing short of a
/// hosted board shows whether its frame reaches the drop code, and in the same
/// coordinates as the pointer.
@Suite("Kanban board drop targets", .serialized)
@MainActor
struct KanbanBoardDropTargetTests {
    @Test("Dropping a card on the trash asks before deleting it", arguments: [false, true])
    func trashAsksBeforeDeleting(scrolled: Bool) async throws {
        let review = makeTask("Synthetic review card", status: .completed)
        let closed = makeTask("Synthetic closed card", status: .completed, isDone: true)
        let board = try await BoardFixture(tasks: [review, closed])
        defer { board.tearDown() }
        if scrolled { try await board.scrollToTrailingEdge() }

        let card = scrolled ? closed : review
        try board.drag(card, to: board.trashCenter())

        try await board.settle { board.window.attachedSheet != nil }
        let sheet = try #require(board.window.attachedSheet, "The drop did not ask to delete the task")
        #expect(board.deleted.isEmpty, "Nothing may be deleted before the user confirms")
        try board.confirm(in: sheet)
        try await board.settle { !board.deleted.isEmpty }
        #expect(board.deleted == [card.id], "The question was not about the card that was dropped")
        #expect(board.doneChanges.isEmpty)
    }

    @Test("Dropping a card on another column still moves it", arguments: [false, true])
    func columnDropsStillMoveCards(scrolled: Bool) async throws {
        let review = makeTask("Synthetic review card", status: .completed)
        let closed = makeTask("Synthetic closed card", status: .completed, isDone: true)
        let board = try await BoardFixture(tasks: [review, closed])
        defer { board.tearDown() }
        if scrolled { try await board.scrollToTrailingEdge() }

        try board.drag(review, to: board.visibleCenter(of: .done))
        try await board.settle { board.doneChanges.count == 1 }
        try board.drag(closed, to: board.visibleCenter(of: .review))
        try await board.settle { board.doneChanges.count == 2 }

        #expect(board.doneChanges == [
            BoardFixture.DoneChange(taskID: review.id, isDone: true),
            BoardFixture.DoneChange(taskID: closed.id, isDone: false)
        ])
        #expect(board.window.attachedSheet == nil)
        #expect(board.deleted.isEmpty)
    }

    @Test("A running card cannot be dropped on the trash")
    func runningCardCannotBeDiscarded() async throws {
        let running = makeTask("Synthetic running card", status: .running)
        let board = try await BoardFixture(tasks: [running])
        defer { board.tearDown() }

        try board.drag(running, to: board.trashCenter())
        try await board.settle { board.window.attachedSheet != nil }

        #expect(board.window.attachedSheet == nil)
        #expect(board.deleted.isEmpty)
        #expect(running.status == .running)
    }

    @Test("Releasing a card beside the tray, over its own column, does nothing")
    func besideTheTrayIsNotADropTarget() async throws {
        let review = makeTask("Synthetic review card", status: .completed)
        let board = try await BoardFixture(tasks: [review])
        defer { board.tearDown() }

        let trash = try board.trashCenter()
        try board.drag(review, to: CGPoint(x: 20, y: trash.y))
        try await board.settle { board.window.attachedSheet != nil }

        #expect(board.window.attachedSheet == nil)
        #expect(board.doneChanges.isEmpty)
    }

    private func makeTask(_ title: String, status: TaskStatus, isDone: Bool = false) -> AgentTask {
        let task = AgentTask(title: title, goal: "Synthetic goal")
        task.status = status
        task.isDone = isDone
        return task
    }
}

@MainActor
private final class BoardFixture {
    struct DoneChange: Equatable {
        let taskID: UUID
        let isDone: Bool
    }

    /// Narrower than Review and Closed together, so the columns scroll.
    private static let size = CGSize(width: 480, height: 720)

    private(set) var deleted: [UUID] = []
    private(set) var doneChanges: [DoneChange] = []
    let window: NSWindow
    private let geometry = KanbanDropGeometry()
    private let host: ClickHostingView

    init(tasks: [AgentTask]) async throws {
        let store = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        store.mainContext.autosaveEnabled = false
        tasks.forEach(store.mainContext.insert)

        window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: -10000, y: -10000), size: Self.size),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        host = ClickHostingView(rootView: AnyView(EmptyView()))
        window.contentView = host
        BoardFixtureLifetime.retained += [store, host, window] as [AnyObject]

        host.rootView = AnyView(
            KanbanBoardView(
                tasks: tasks,
                onOpenTask: { _ in },
                onDeleteTasks: { [weak self] in self?.deleted += $0.map(\.id) },
                onSetDoneState: { [weak self] in
                    self?.doneChanges.append(DoneChange(taskID: $0.id, isDone: $1))
                },
                dropGeometry: geometry
            )
            .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
            .modelContainer(store)
        )
        host.layoutSubtreeIfNeeded()
        window.orderBack(nil)
        try await settle { tasks.allSatisfy { self.geometry.taskFrames[$0.id] != nil } }
    }

    // MARK: Targets, in the board's coordinates

    func trashCenter() throws -> CGPoint {
        let trash = geometry.utilityDropFrame
        try #require(!trash.isNull, "The board never learned where its trash is")
        return CGPoint(x: trash.midX, y: trash.midY)
    }

    func visibleCenter(of category: KanbanCategory) throws -> CGPoint {
        try visibleCenter(of: #require(geometry.columnFrames[category]))
    }

    private func visibleCenter(of frame: CGRect) throws -> CGPoint {
        let viewport = CGRect(
            x: 0, y: 0,
            width: Self.size.width - KanbanBoardLayout.outerPadding * 2,
            height: Self.size.height - KanbanBoardLayout.outerPadding * 2
        )
        let visible = frame.intersection(viewport)
        try #require(!visible.isEmpty, "The target is scrolled out of view")
        return CGPoint(x: visible.midX, y: visible.midY)
    }

    // MARK: Actions

    func scrollToTrailingEdge() async throws {
        let scrollView = try #require(
            scrollViews(in: host).first { ($0.documentView?.frame.width ?? 0) > $0.contentSize.width + 1 },
            "The columns do not scroll at this width"
        )
        let before = try #require(geometry.columnFrames[.done]).minX
        let offset = try #require(scrollView.documentView).frame.width - scrollView.contentSize.width
        scrollView.contentView.scroll(to: NSPoint(x: offset, y: 0))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        try await settle { (self.geometry.columnFrames[.done]?.minX ?? before) < before - 1 }
        try #require(try #require(geometry.columnFrames[.done]).minX < before - 1)
    }

    /// Synchronous on purpose. A suspension between mouse-down and mouse-up lets
    /// another suite click in its own window mid-drag, and that click is lost.
    func drag(_ task: AgentTask, to end: CGPoint) throws {
        let start = try visibleCenter(of: #require(geometry.taskFrames[task.id]))
        try send(.leftMouseDown, at: start)
        for step in 1...8 {
            let progress = CGFloat(step) / 8
            try send(.leftMouseDragged, at: CGPoint(
                x: start.x + (end.x - start.x) * progress,
                y: start.y + (end.y - start.y) * progress
            ))
        }
        try send(.leftMouseUp, at: end)
    }

    /// Events go only to this offscreen window. They never enter the system
    /// event queue or reach the user's ASTRA app.
    private func send(_ type: NSEvent.EventType, at point: CGPoint) throws {
        let inHost = NSPoint(
            x: point.x + KanbanBoardLayout.outerPadding,
            y: point.y + KanbanBoardLayout.outerPadding
        )
        window.sendEvent(try #require(NSEvent.mouseEvent(
            with: type, location: host.convert(inHost, to: nil), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        )))
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }

    /// Gives SwiftUI up to 100 turns to reach `done`. Callers assert the result,
    /// so a test for "nothing happens" waits all of them out.
    func settle(until done: () -> Bool) async throws {
        for _ in 0..<100 where !done() {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// "Delete" is the last button of the card, at its lower right corner.
    func confirm(in sheet: NSWindow) throws {
        let point = NSPoint(x: sheet.frame.width - 24 - 20, y: 24 + 12)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            sheet.sendEvent(try #require(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            )))
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
    }

    func tearDown() {
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
        window.contentView = nil
        window.orderOut(nil)
    }
}

@MainActor
private final class ClickHostingView: NSHostingView<AnyView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// SwiftUI can keep model-reading callbacks after an offscreen window goes
/// away, so the store has to outlive every later suite in the process.
@MainActor
private enum BoardFixtureLifetime {
    static var retained: [AnyObject] = []
}
