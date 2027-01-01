import Foundation

/// One process of a task that is on, and the page whose address it was given.
///
/// Only a launch makes one. Previews and plans read the same address and start
/// nothing, so they do not count.
struct ShelfBrowserRun: Equatable, Sendable {
    let id: UUID
    let owner: ShelfBrowserOwner
    /// The run of the task. ASTRA can start a second process for the same run.
    let runID: UUID?
    /// The session whose token the process holds. A token that was replaced
    /// before the process started belongs to no session.
    let sessionID: UUID?
    /// That token, so that it can be refused when the process is gone. Never
    /// for a log.
    let token: String?
    var pageChanges: TaskPageChanges
}

/// What happens to a run, for whoever keeps the state of a page.
enum ShelfBrowserRunEvent: Equatable, Sendable {
    case began(ShelfBrowserRun)
    /// The person pressed Stop. The process can still be there for a moment.
    case stopped(ShelfBrowserRun)
    /// The process is gone, for whatever reason.
    case ended(ShelfBrowserRun)
}

/// The runs that are on. A list and not a dictionary: the identifier of a task
/// that was read back from its launch is equal to the live one, but has another
/// hash.
struct ShelfBrowserRuns {
    private(set) var all: [ShelfBrowserRun] = []
    /// Tasks whose last run had to ask. The browser of today keeps its token
    /// after a run, and a script that is still there must not get more than the
    /// run had.
    private var asked: [ShelfBrowserOwner] = []

    func current(of owner: ShelfBrowserOwner) -> ShelfBrowserRun? { all.last { $0.owner == owner } }

    func pageChanges(of owner: ShelfBrowserOwner) -> TaskPageChanges {
        current(of: owner)?.pageChanges ?? (asked.contains(owner) ? .approved([]) : .free)
    }

    mutating func began(_ run: ShelfBrowserRun) {
        all.append(run)
        asked.removeAll { $0 == run.owner }
    }

    mutating func approve(_ commands: Set<String>, in run: ShelfBrowserRun) {
        guard let index = all.firstIndex(where: { $0.id == run.id }) else { return }
        all[index].pageChanges.approve(commands)
    }

    /// False for a run that ended before.
    mutating func ended(_ run: ShelfBrowserRun) -> Bool {
        guard let index = all.firstIndex(where: { $0.id == run.id }) else { return false }
        let ended = all.remove(at: index)
        if ended.pageChanges != .free, !asked.contains(ended.owner) { asked.append(ended.owner) }
        return true
    }
}
