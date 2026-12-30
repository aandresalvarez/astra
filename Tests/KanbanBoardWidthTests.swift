import AppKit
import ASTRAModels
import ASTRAPersistence
import SwiftData
import SwiftUI
import Testing
@testable import ASTRA

@Suite("Kanban board on a page", .serialized)
@MainActor
struct KanbanBoardWidthTests {
    private static let lanes: [KanbanCategory] = [.queued, .running, .review, .done]

    private func widths(
        _ columns: [KanbanCategory], page: CGFloat, density: KanbanBoardDensity = .spacious
    ) -> [CGFloat] {
        columns.map { KanbanBoardWidth.width(of: $0, among: columns, density: density, pageWidth: page) }
    }

    // MARK: The rule

    @Test("The columns fill the page to the point, in whole points", arguments: KanbanBoardDensity.allCases)
    func columnsFillThePage(density: KanbanBoardDensity) {
        for columns in [Self.lanes, [.review, .done], [.running, .review, .done]] {
            let usual = KanbanBoardLayout.contentWidth(for: columns, density: density)
            for page in stride(from: usual + 5, through: 2_400, by: 37.5) {
                let widths = widths(columns, page: page, density: density)
                let row = widths.reduce(0, +) + KanbanBoardLayout.columnSpacing * CGFloat(columns.count - 1)
                #expect(row == page.rounded(.down) - KanbanBoardWidth.rowInset * 2)
                #expect(widths.allSatisfy { $0 == $0.rounded() })
                #expect(zip(columns, widths).allSatisfy { $1 >= density.columnWidth(for: $0) })
            }
        }
    }

    @Test("The columns keep their proportions")
    func columnsKeepTheirProportions() {
        // Twice the usual 220, 220, 380 and 280, plus the gaps and the insets.
        #expect(widths(Self.lanes, page: 2_200 + 36 + 4) == [440, 440, 760, 560])
        #expect(widths([.review, .done], page: 1_320 + 12 + 4) == [760, 560])
    }

    @Test("On a narrow page each column keeps its usual width", arguments: [0, 300, 700, 1_139, 1_140])
    func narrowPage(page: Int) {
        #expect(widths(Self.lanes, page: CGFloat(page)) == [220, 220, 380, 280])
    }

    @Test("A column that is not in the row keeps its usual width")
    func columnOutsideTheRow() {
        #expect(KanbanBoardWidth.width(of: .queued, among: [.review], density: .compact, pageWidth: 2_000) == 154)
        #expect(KanbanBoardWidth.width(of: .queued, among: [], density: .compact, pageWidth: 2_000) == 154)
    }

    // MARK: The board on the screen

    @Test("The board records the wide columns, over the whole height")
    func boardFillsThePage() async throws {
        let board = try await PageBoard(size: CGSize(width: 1_200, height: 900), fillsPage: true)
        defer { board.tearDown() }
        let review = try #require(board.geometry.columnFrames[.review])
        let done = try #require(board.geometry.columnFrames[.done])
        let page = board.page

        #expect([review.width, done.width] == widths([.review, .done], page: page.width))
        #expect(abs(review.minX - KanbanBoardWidth.rowInset) < 1)
        #expect(abs(done.maxX - (page.width - KanbanBoardWidth.rowInset)) < 1)
        #expect(review.height > KanbanBoardDensity.spacious.columnMaxHeight + 100)
        #expect(review.height == done.height)
        #expect(review.maxY <= page.height)
    }

    @Test("A page too narrow for the columns keeps today's widths")
    func narrowBoard() async throws {
        let board = try await PageBoard(size: CGSize(width: 480, height: 900), fillsPage: true)
        defer { board.tearDown() }
        #expect(board.geometry.columnFrames[.review]?.width == 380)
        #expect(board.geometry.columnFrames[.done]?.width == 280)
    }

    @Test("Without the option the board stays as it was")
    func usualBoard() async throws {
        let board = try await PageBoard(size: CGSize(width: 1_200, height: 900), fillsPage: false)
        defer { board.tearDown() }
        let review = try #require(board.geometry.columnFrames[.review])
        #expect(review.width == 380)
        #expect(board.geometry.columnFrames[.done]?.width == 280)
        #expect(review.height < KanbanBoardDensity.spacious.columnMaxHeight + 100)
    }

    @Test("A card finds the column under it, also where only the wide column reaches")
    func dropFollowsTheWideColumns() async throws {
        let board = try await PageBoard(size: CGSize(width: 1_200, height: 900), fillsPage: true)
        defer { board.tearDown() }
        let review = try #require(board.geometry.columnFrames[.review])

        // Closed starts at 394 with the usual widths, and here it is still Review.
        try board.drag(to: CGPoint(x: review.maxX - 20, y: 700))
        try await board.settle { !board.doneChanges.isEmpty }
        #expect(board.doneChanges.isEmpty)

        // Past the end of the usual row, and near the bottom of the page.
        try board.drag(to: CGPoint(x: board.page.width - 20, y: board.page.height - 30))
        try await board.settle { !board.doneChanges.isEmpty }
        #expect(board.doneChanges == [true])
    }
}

/// One card in Review and one in Closed, on a page of a given size.
@MainActor
private final class PageBoard {
    let geometry = KanbanDropGeometry()
    /// The board's own coordinates: the page without the board's padding.
    let page: CGSize
    private(set) var doneChanges: [Bool] = []
    private let window: NSWindow
    private let host: PageHostingView
    private let card: AgentTask

    init(size: CGSize, fillsPage: Bool) async throws {
        let store = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        store.mainContext.autosaveEnabled = false
        card = AgentTask(title: "Synthetic review card", goal: "Synthetic goal")
        let closed = AgentTask(title: "Synthetic closed card", goal: "Synthetic goal")
        let tasks = [card, closed]
        tasks.forEach {
            $0.status = .completed
            store.mainContext.insert($0)
        }
        closed.isDone = true

        page = CGSize(
            width: size.width - KanbanBoardLayout.outerPadding * 2,
            height: size.height - KanbanBoardLayout.outerPadding * 2
        )
        window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: -10000, y: -10000), size: size),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        host = PageHostingView(rootView: AnyView(EmptyView()))
        window.contentView = host
        PageBoardLifetime.retained += [store, host, window] as [AnyObject]
        // The density is a saved preference; these tests are about the default one.
        host.rootView = AnyView(
            KanbanBoardView(
                tasks: tasks,
                onOpenTask: { _ in },
                onDeleteTask: { _ in },
                onSetDoneState: { [weak self] in self?.doneChanges.append($1) },
                fillsPage: fillsPage,
                dropGeometry: geometry
            )
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .modelContainer(store)
            .defaultAppStorage(InMemoryDefaults())
        )
        host.layoutSubtreeIfNeeded()
        window.orderBack(nil)
        try await settle {
            self.geometry.taskFrames[self.card.id] != nil && self.geometry.columnFrames[.done] != nil
        }
    }

    /// Synchronous, like the drags of `KanbanBoardDropTargetTests`: another suite
    /// must not click between mouse-down and mouse-up.
    func drag(to end: CGPoint) throws {
        let frame = try #require(geometry.taskFrames[card.id])
        let start = CGPoint(x: frame.midX, y: frame.midY)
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

    func settle(until done: () -> Bool) async throws {
        for _ in 0..<100 where !done() {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func tearDown() {
        window.contentView = nil
        window.orderOut(nil)
    }
}

@MainActor
private final class PageHostingView: NSHostingView<AnyView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// The store has to outlive the board's callbacks; see `KanbanBoardDropTargetTests`.
@MainActor
private enum PageBoardLifetime {
    static var retained: [AnyObject] = []
}
