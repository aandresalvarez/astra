import Foundation
import SwiftData
import ASTRACore
import ASTRAModels

/// Which cards each column of the page shows, and in what order.
///
/// Finished tasks stay in Review until someone closes them, so on a real board
/// most of Review is old. The page shows first what needs the person, and folds
/// what nobody touched for a week.
struct KanbanPageContent {
    struct Lane: Identifiable {
        let category: KanbanCategory
        var tasks: [AgentTask]
        /// Review only: what the fold holds.
        var older: [AgentTask] = []

        var id: KanbanCategory { category }
        var count: Int { tasks.count + older.count }
    }

    /// What the page knows about its tasks beyond the tasks themselves.
    struct Context: Equatable {
        /// Any moment of the day that the ages count to.
        var now = Date()
        /// Tasks that a waiting message is about to run again.
        var busy: Set<PersistentIdentifier> = []
        /// The ones among them whose message waits for a decision of the person,
        /// the ones that stopped because of a capability, and the ones that wait
        /// at their page.
        var asking: Set<PersistentIdentifier> = []
        /// The last of these. They are in Review also while their run is on: the
        /// agent does nothing until the person was at the page.
        var atPage: Set<PersistentIdentifier> = []
        /// Tasks that the person put back in Review on this page. One that went
        /// straight into the closed fold would seem lost.
        var reopened: Set<PersistentIdentifier> = []
        /// Nothing waits for the person there, so nothing comes first. And
        /// nothing is folded: soon everything would be older than a week.
        var isArchived = false
    }

    /// Review and Closed always, Queued and Running when they have tasks. A
    /// draft has no card.
    let lanes: [Lane]
    /// The tasks that need input.
    let waiting: [AgentTask]

    var isEmpty: Bool { lanes.allSatisfy { $0.count == 0 } }

    subscript(category: KanbanCategory) -> Lane {
        lanes.first { $0.category == category } ?? Lane(category: category, tasks: [])
    }

    init(tasks: [AgentTask], context: Context = Context(), calendar: Calendar = .current) {
        var members: [KanbanCategory: [AgentTask]] = [:]
        for task in tasks {
            let isAtPage = !context.atPage.isEmpty && context.atPage.contains(task.persistentModelID)
            guard let category = isAtPage ? .review : KanbanCategory.allCases.first(where: { $0.includes(task) })
            else { continue }
            members[category, default: []].append(task)
        }

        var lanes: [Lane] = []
        let queued = KanbanCategory.queued.sortedTasks(from: members[.queued] ?? [])
        if !queued.isEmpty { lanes.append(Lane(category: .queued, tasks: queued)) }
        // Not by date: each piece of an answer moves it, and cards of tasks
        // that run together would change places all the time.
        let running = (members[.running] ?? []).sorted {
            ($0.createdAt, $0.id.uuidString) > ($1.createdAt, $1.id.uuidString)
        }
        if !running.isEmpty { lanes.append(Lane(category: .running, tasks: running)) }

        var review = Lane(category: .review, tasks: [])
        let oldest = AllTasksContent.firstRecentDay(now: context.now, calendar: calendar)
        let rank = { (task: AgentTask) in
            context.isArchived ? 0 : ReviewRank(task: task, asking: context.asking).rawValue
        }
        for task in Self.newestFirst(members[.review] ?? [], rank: rank) {
            if Self.folds(task, context: context, oldest: oldest) {
                review.older.append(task)
            } else {
                review.tasks.append(task)
            }
        }
        lanes.append(review)
        lanes.append(Lane(category: .done, tasks: Self.newestFirst(members[.done] ?? [])))

        self.lanes = lanes
        waiting = context.isArchived ? [] : review.tasks.filter { $0.status == .pendingUser }
    }

    enum ReviewRank: Int {
        case needsInput, newResult, pinned, rest

        init(task: AgentTask, asking: Set<PersistentIdentifier> = []) {
            if task.status == .pendingUser || asking.contains(task.persistentModelID) {
                self = .needsInput
            } else if KanbanPageContent.isNewResult(task) {
                self = .newResult
            } else {
                self = task.isPinned ? .pinned : .rest
            }
        }
    }

    /// A result nobody has opened. A task that needs input says so itself.
    static func isNewResult(_ task: AgentTask) -> Bool {
        task.status != .pendingUser && SidebarTaskIndex.isUnreadTask(task)
    }

    private static func folds(_ task: AgentTask, context: Context, oldest: Date) -> Bool {
        guard !context.isArchived else { return false }
        guard ReviewRank(task: task, asking: context.asking) == .rest, TaskLastActivity.date(of: task) < oldest else { return false }
        let id = task.persistentModelID
        return !context.busy.contains(id) && !context.reopened.contains(id)
    }

    /// Equal dates still have one order, whatever order the store returns.
    private static func newestFirst(_ tasks: [AgentTask], rank: (AgentTask) -> Int = { _ in 0 }) -> [AgentTask] {
        tasks
            .map { (task: $0, rank: rank($0), date: TaskLastActivity.date(of: $0), created: $0.createdAt, id: $0.id.uuidString) }
            .sorted {
                if $0.rank != $1.rank { return $0.rank < $1.rank }
                if $0.date != $1.date { return $0.date > $1.date }
                if $0.created != $1.created { return $0.created > $1.created }
                return $0.id < $1.id
            }
            .map(\.task)
    }
}

/// The content of the page, computed again only when a task that is on it, or
/// what the page knows about them, has changed.
///
/// A class in `@State`, like the board's own bucket cache: the write happens
/// while a body runs and must not start another one.
@MainActor
final class KanbanPageContentCache {
    /// What decides where a card is. The body reads all of it, so a change of
    /// any of these runs the body again.
    private struct Mark: Equatable {
        let task: ObjectIdentifier
        let taskStatus: TaskStatus
        let isDone: Bool
        let isPinned: Bool
        let isUnread: Bool
        let queuePosition: Int
        let createdAt: Date
        let updatedAt: Date
        let completedAt: Date?

        init(_ task: AgentTask) {
            self.task = ObjectIdentifier(task)
            taskStatus = task.status
            isDone = task.isDone
            isPinned = task.isPinned
            isUnread = task.shouldShowUnread
            queuePosition = task.queuePosition
            createdAt = task.createdAt
            // It moves with each piece of an answer and orders nothing there.
            updatedAt = taskStatus == .running ? task.createdAt : task.updatedAt
            completedAt = task.completedAt
        }
    }

    private var marks: [Mark] = []
    private var context: KanbanPageContent.Context?
    private var content: KanbanPageContent?
    /// For tests.
    private(set) var computations = 0

    func content(for tasks: [AgentTask], context: KanbanPageContent.Context) -> KanbanPageContent {
        // The query lets go of a deleted task a moment after it is gone.
        let tasks = tasks.filter(\.isLive)
        let marks = tasks.map(Mark.init)
        if let content, self.context == context, self.marks == marks { return content }
        let content = KanbanPageContent(tasks: tasks, context: context)
        self.marks = marks
        self.context = context
        self.content = content
        computations += 1
        return content
    }
}

/// What a card says under its title.
@MainActor
struct KanbanPageCardLine: Equatable {
    let isFromRoutine: Bool
    /// Only in Review. Elsewhere the column already says it.
    let state: WorkspaceHeaderTaskState?
    let age: String
    /// The whole date, for the tooltip.
    let date: String

    init(
        task: AgentTask,
        category: KanbanCategory,
        activity: TaskActivityPresentation? = nil,
        stop: CapabilityStop? = nil,
        wait: TaskPageWait? = nil,
        now: Date = Date(),
        calendar: Calendar = .current
    ) {
        let last = TaskLastActivity.date(of: task)
        isFromRoutine = task.originScheduleID != nil
        state = category == .review
            ? .resolve(status: task.status, isDone: task.isDone, activity: activity, stop: stop, wait: wait)
            : nil
        age = TaskLastActivity.daysLabel(for: last, now: now, calendar: calendar)
        date = Formatters.fullDate(last)
    }
}

/// What the fold's place says after "Close all", and what "Undo" opens again.
struct KanbanCloseNote: Equatable {
    let closed: [PersistentIdentifier]
    /// Tasks that a routine continues. They stay in Review.
    let stayed: Int

    init(closed: [AgentTask], of asked: [AgentTask]) {
        self.closed = closed.map(\.persistentModelID)
        // One that was deleted or closed elsewhere in the meantime did not stay.
        stayed = asked.filter { $0.isLive && !$0.isDone }.count
    }

    var text: String {
        guard !closed.isEmpty else {
            return stayed == 1
                ? "This task stays, because a routine uses it."
                : "These \(stayed) tasks stay, because a routine uses them."
        }
        let done = closed.count == 1 ? "1 task closed" : "\(closed.count) tasks closed"
        switch stayed {
        case 0: return done
        case 1: return "\(done). 1 stays, because a routine uses it."
        default: return "\(done). \(stayed) stay, because a routine uses them."
        }
    }

    /// The tasks this closed that still exist and are still closed.
    func reopenable(in tasks: [AgentTask]) -> [AgentTask] {
        let ids = Set(closed)
        return tasks.filter { $0.isLive && ids.contains($0.persistentModelID) && $0.isDone }
    }
}
