import AppKit
import Foundation
import SwiftData
import SwiftUI
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRA

@Suite("Kanban board page", .serialized)
@MainActor
struct KanbanBoardPageTests {
    private let store: ModelContainer
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        store = try ModelContainer(
            for: ASTRASchema.current,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        store.mainContext.autosaveEnabled = false
        PageTestLifetime.retained.append(store)
    }

    private func makeTask(
        _ title: String,
        _ status: TaskStatus = .completed,
        daysAgo: Int = 0,
        isDone: Bool = false,
        isPinned: Bool = false,
        isUnread: Bool = false
    ) -> AgentTask {
        let task = AgentTask(title: title, goal: "goal")
        store.mainContext.insert(task)
        let date = now.addingTimeInterval(-Double(daysAgo) * 86_400)
        task.status = status
        task.createdAt = date.addingTimeInterval(-3_600)
        task.updatedAt = date
        task.completedAt = task.isTerminal ? date : nil
        task.isDone = isDone
        task.isPinned = isPinned
        task.unreadAt = isUnread ? date : nil
        return task
    }

    private func content(
        _ tasks: [AgentTask], busy: Set<PersistentIdentifier> = [], reopened: Set<PersistentIdentifier> = []
    ) -> KanbanPageContent {
        KanbanPageContent(tasks: tasks, context: .init(now: now, busy: busy, reopened: reopened))
    }

    // MARK: Columns and order

    @Test("Queued and Running have a column only with tasks, and a draft has no card")
    func columns() {
        #expect(content([makeTask("draft", .draft)]).lanes.map(\.category) == [.review, .done])
        #expect(content([]).isEmpty)
        #expect(content([makeTask("queued", .queued)]).lanes.map(\.category) == [.queued, .review, .done])
        #expect(content([makeTask("running", .running)]).lanes.map(\.category) == [.running, .review, .done])
    }

    @Test("Review shows what needs the person, then new results, then pins, then the rest, newest first")
    func reviewOrder() {
        let tasks = [
            makeTask("rest old", daysAgo: 3),
            makeTask("rest new", .failed, daysAgo: 1),
            makeTask("pin old", daysAgo: 20, isPinned: true),
            makeTask("pin new", daysAgo: 2, isPinned: true),
            makeTask("result old", daysAgo: 6, isUnread: true),
            makeTask("result new", .failed, daysAgo: 4, isPinned: true, isUnread: true),
            makeTask("input old", .pendingUser, daysAgo: 40),
            makeTask("input new", .pendingUser, daysAgo: 5, isUnread: true)
        ]
        let order = [
            "input new", "input old", "result new", "result old", "pin new", "pin old", "rest new", "rest old"
        ]
        #expect(content(tasks)[.review].tasks.map(\.title) == order)
        #expect(content(tasks.reversed())[.review].tasks.map(\.title) == order)
        #expect(content(tasks).waiting.map(\.title) == ["input new", "input old"])
    }

    @Test("A message that waits for the person comes before new results")
    func asking() {
        let asks = makeTask("asks", daysAgo: 30)
        let tasks = [makeTask("result", isUnread: true), asks]
        let context = KanbanPageContent.Context(
            now: now, busy: [asks.persistentModelID], asking: [asks.persistentModelID])
        let review = KanbanPageContent(tasks: tasks, context: context)[.review]
        #expect(review.tasks.map(\.title) == ["asks", "result"])
    }

    @Test("Running tasks keep their places while they answer, and the columns are not computed again")
    func runningOrder() {
        let first = makeTask("first", .running, daysAgo: 1)
        let second = makeTask("second", .running)
        let cache = KanbanPageContentCache()
        let context = KanbanPageContent.Context(now: now)
        func running() -> [String] { cache.content(for: [first, second], context: context)[.running].tasks.map(\.title) }
        #expect(running() == ["second", "first"])
        first.updatedAt = now.addingTimeInterval(60)
        #expect(running() == ["second", "first"])
        #expect(cache.computations == 1)
    }

    @Test("Closed is newest first, also past its first cards")
    func closedOrder() {
        let tasks = (0..<9).map { makeTask("\($0)", daysAgo: $0 * 5, isDone: true) }
        let closed = content(tasks.shuffled())[.done]
        #expect(closed.tasks.map(\.title) == (0..<9).map(String.init))
        #expect(closed.older.isEmpty)
        #expect(KanbanPageLaneView.closedLimit == 6)
    }

    // MARK: The fold

    @Test("Finished tasks fold after a week", arguments: [
        TaskStatus.completed, .failed, .cancelled, .budgetExceeded
    ])
    func folds(status: TaskStatus) {
        let old = makeTask("old", status, daysAgo: 8)
        let recent = makeTask("recent", status, daysAgo: 7)
        let review = content([old, recent])[.review]
        #expect(review.tasks.map(\.title) == ["recent"])
        #expect(review.older.map(\.title) == ["old"])
        #expect(review.count == 2)
    }

    @Test("What needs the person, a new result, a pin and a task at work never fold")
    func neverFolds() {
        let busy = makeTask("busy", daysAgo: 30)
        let reopened = makeTask("reopened", daysAgo: 30)
        let tasks = [
            makeTask("input", .pendingUser, daysAgo: 30),
            makeTask("result", daysAgo: 30, isUnread: true),
            makeTask("pin", daysAgo: 30, isPinned: true),
            busy, reopened
        ]
        let review = content(
            tasks, busy: [busy.persistentModelID], reopened: [reopened.persistentModelID]
        )[.review]
        #expect(review.older.isEmpty)
        #expect(review.tasks.count == 5)
    }

    @Test("A Review with only old tasks still has them")
    func allOld() {
        let review = content((9..<20).map { makeTask("\($0)", daysAgo: $0) })[.review]
        #expect(review.tasks.isEmpty)
        #expect(review.older.count == 11)
        #expect(review.count == 11)
    }

    // MARK: The cache

    @Test("The columns are computed again when a pin, a result, a completion or the day changes, and not before")
    func cache() {
        let task = makeTask("task", daysAgo: 7)
        let tasks = [task, makeTask("other")]
        let cache = KanbanPageContentCache()
        var context = KanbanPageContent.Context(now: now)
        func read() -> KanbanPageContent { cache.content(for: tasks, context: context) }

        #expect(read()[.review].older.isEmpty)
        _ = read()
        #expect(cache.computations == 1)

        context.now = now.addingTimeInterval(86_400)
        #expect(read()[.review].older.map(\.title) == ["task"])
        task.isPinned = true
        #expect(read()[.review].older.isEmpty)
        task.isPinned = false
        task.unreadAt = now
        #expect(read()[.review].tasks.first === task)
        task.unreadAt = nil
        task.completedAt = context.now
        #expect(read()[.review].older.isEmpty)
        task.isDone = true
        #expect(read()[.done].tasks.first === task)
        #expect(cache.computations == 6)
        _ = read()
        #expect(cache.computations == 6)
    }

    @Test("A deleted task leaves the page at once")
    func deletedTask() throws {
        let task = makeTask("task")
        try store.mainContext.save()
        let cache = KanbanPageContentCache()
        let context = KanbanPageContent.Context(now: now)
        #expect(cache.content(for: [task], context: context)[.review].count == 1)
        store.mainContext.delete(task)
        try store.mainContext.save()
        #expect(cache.content(for: [task], context: context)[.review].count == 0)
    }

    // MARK: The second line of a card

    @Test("In Review a card says how the task ended", arguments: [
        (TaskStatus.pendingUser, "Needs input"),
        (.completed, "Run finished"),
        (.failed, "Run failed"),
        (.cancelled, "Cancelled"),
        (.budgetExceeded, "Budget hit")
    ])
    func reviewLine(status: TaskStatus, words: String) {
        let line = KanbanPageCardLine(task: makeTask("task", status, daysAgo: 7), category: .review, now: now)
        #expect(line.state?.title == words)
        #expect(line.age == "7 days ago")
        #expect(line.date == Formatters.fullDate(now.addingTimeInterval(-7 * 86_400)))
        #expect(!line.isFromRoutine)
    }

    @Test("In the other columns a card says only when")
    func otherLines() {
        #expect(KanbanPageCardLine(task: makeTask("a", .queued), category: .queued, now: now).state == nil)
        #expect(KanbanPageCardLine(task: makeTask("b", .running), category: .running, now: now).state == nil)
        let closed = KanbanPageCardLine(task: makeTask("c", daysAgo: 1, isDone: true), category: .done, now: now)
        #expect(closed.state == nil)
        #expect(closed.age == "1 day ago")
    }

    @Test("A task that a routine made says so")
    func routineLine() {
        let task = makeTask("task")
        task.originScheduleID = UUID()
        #expect(KanbanPageCardLine(task: task, category: .review, now: now).isFromRoutine)
    }

    // MARK: Close all and Undo

    @Test("The note counts what closed and what stayed", arguments: [
        (1, 1, "1 task closed"),
        (22, 22, "22 tasks closed"),
        (20, 21, "20 tasks closed. 1 stays, because a routine uses it."),
        (20, 22, "20 tasks closed. 2 stay, because a routine uses them."),
        (0, 1, "This task stays, because a routine uses it."),
        (0, 3, "These 3 tasks stay, because a routine uses them.")
    ])
    func noteText(closed: Int, asked: Int, text: String) {
        let tasks = (0..<asked).map { makeTask("\($0)", isDone: $0 < closed) }
        #expect(KanbanCloseNote(closed: Array(tasks.prefix(closed)), of: tasks).text == text)
    }

    @Test("Undo opens only what this closed, while it exists and is still closed")
    func reopenable() throws {
        let tasks = (0..<4).map { makeTask("\($0)", daysAgo: 20, isDone: true) }
        let other = makeTask("closed before", isDone: true)
        try store.mainContext.save()
        let note = KanbanCloseNote(closed: tasks, of: tasks)
        #expect(note.reopenable(in: tasks + [other]).map(\.title) == ["0", "1", "2", "3"])

        tasks[1].isDone = false
        store.mainContext.delete(tasks[2])
        try store.mainContext.save()
        #expect(note.reopenable(in: tasks + [other]).map(\.title) == ["0", "3"])
    }

    // MARK: Drops

    @Test("The tray comes before the column under it, and takes only what the card can do")
    func dropTargets() {
        let geometry = KanbanDropGeometry()
        geometry.columnFrames = [
            .review: CGRect(x: 0, y: 0, width: 400, height: 600),
            .done: CGRect(x: 412, y: 0, width: 300, height: 600)
        ]
        geometry.trayFrames[.queued] = CGRect(x: 420, y: 540, width: 80, height: 36)
        geometry.utilityDropFrame = CGRect(x: 520, y: 540, width: 80, height: 36)
        func target(_ point: CGPoint, _ destinations: [KanbanCategory], canDelete: Bool = true) -> KanbanDropTarget? {
            KanbanPageDrag.target(at: point, for: .init(
                task: makeTask("task"), category: .review, frame: .zero,
                destinations: destinations, canDelete: canDelete
            ), in: geometry)
        }
        #expect(target(CGPoint(x: 560, y: 200), [.queued, .done]) == .category(.done))
        #expect(target(CGPoint(x: 450, y: 560), [.queued, .done]) == .category(.queued))
        #expect(target(CGPoint(x: 560, y: 560), [.queued, .done]) == .discard)
        #expect(target(CGPoint(x: 560, y: 560), [.done], canDelete: false) == .category(.done))
        #expect(target(CGPoint(x: 100, y: 100), [.queued, .done]) == nil)
    }

    // MARK: On the screen

    @Test("An old Review shows no card, and the usual board shows them all")
    func hostedFold() async throws {
        let old = (0..<3).map { makeTask("old \($0)", daysAgo: 20 + $0) }
        let recent = makeTask("closed", isDone: true)
        // The page counts from the real day.
        old.forEach { $0.completedAt = Date().addingTimeInterval(-20 * 86_400); $0.createdAt = .distantPast }

        let page = await HostedBoard(tasks: old + [recent], fillsPage: true, store: store) {
            $0.taskFrames[recent.id] != nil
        }
        defer { page.close() }
        #expect(page.geometry.columnFrames[.review] != nil)
        #expect(old.allSatisfy { page.geometry.taskFrames[$0.id] == nil })

        let usual = await HostedBoard(tasks: old + [recent], fillsPage: false, store: store) { geometry in
            old.allSatisfy { geometry.taskFrames[$0.id] != nil }
        }
        defer { usual.close() }
        #expect(old.allSatisfy { usual.geometry.taskFrames[$0.id] != nil })
    }

    @Test("The usual board keeps its columns and their order")
    func usualBoard() {
        let tasks = [
            makeTask("old", daysAgo: 30), makeTask("new"), makeTask("input", .pendingUser, daysAgo: 3),
            makeTask("draft", .draft)
        ]
        #expect(KanbanCategory.allCases == [.drafts, .queued, .running, .review, .done])
        let review = KanbanCategory.review.sortedTasks(from: tasks.filter(KanbanCategory.review.includes))
        #expect(review.map(\.title) == ["input", "new", "old"])
        #expect(KanbanCategory.drafts.includes(tasks[3]))
    }
}

@MainActor
private final class HostedBoard {
    let geometry = KanbanDropGeometry()
    private let window: NSWindow

    init(
        tasks: [AgentTask], fillsPage: Bool, store: ModelContainer,
        until isReady: (KanbanDropGeometry) -> Bool
    ) async {
        let size = CGSize(width: 1_200, height: 900)
        window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: -10000, y: -10000), size: size),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: KanbanBoardView(
            tasks: tasks,
            onOpenTask: { _ in },
            onDeleteTask: { _ in },
            fillsPage: fillsPage,
            dropGeometry: geometry
        )
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .modelContainer(store)
        .defaultAppStorage(InMemoryDefaults()))
        window.contentView = host
        PageTestLifetime.retained += [host, window] as [AnyObject]
        host.layoutSubtreeIfNeeded()
        window.orderBack(nil)
        for _ in 0..<200 where !isReady(geometry) {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func close() {
        window.contentView = nil
        window.orderOut(nil)
    }
}

/// Views and stores outlive the callbacks of a hosted board.
@MainActor
private enum PageTestLifetime {
    static var retained: [AnyObject] = []
}
