import Foundation
import Testing
import ASTRAModels
@testable import ASTRA

@Suite("Workspace bar list")
struct WorkspaceBarListTests {
    private func workspace(_ name: String, starred: Bool = false, archived: Bool = false) -> Workspace {
        let workspace = Workspace(name: name, primaryPath: "/tmp/example/\(name)")
        workspace.isStarred = starred
        workspace.archivedAt = archived ? Date(timeIntervalSince1970: 1) : nil
        return workspace
    }

    private func names(_ list: WorkspaceBarList) -> [String] {
        list.entries.map { entry in
            switch entry {
            case .workspace(let workspace): workspace.name
            case .others(let others): "others:\(others.count)"
            case .archived(let archived): "archived:\(archived.count)"
            }
        }
    }

    private func others(_ list: WorkspaceBarList) -> WorkspaceBarList.Others? {
        for case .others(let others) in list.entries { return others }
        return nil
    }

    @Test("Starred workspaces stay on screen and the others close behind one row")
    func closedGroupHidesUnstarred() {
        let list = WorkspaceBarList(
            ordered: [workspace("Alpha", starred: true), workspace("Beta"), workspace("Gamma")],
            selectedID: nil,
            isOthersOpen: false
        )
        #expect(names(list) == ["Alpha", "others:2"])
        #expect(others(list)?.hiddenCount == 2)
    }

    @Test("The open group lists every workspace in the given order")
    func openGroupListsAll() {
        let list = WorkspaceBarList(
            ordered: [workspace("Alpha", starred: true), workspace("Gamma"), workspace("Beta")],
            selectedID: nil,
            isOthersOpen: true
        )
        #expect(names(list) == ["Alpha", "others:2", "Gamma", "Beta"])
        #expect(others(list)?.hiddenCount == 0)
    }

    @Test("The selected workspace is on screen, whether the group is open or closed", arguments: [true, false])
    func selectedIsAlwaysVisible(isOpen: Bool) {
        let all = [workspace("Alpha", starred: true), workspace("Beta"), workspace("Gamma"), workspace("Delta", starred: true)]
        for selected in all {
            let ordered = WorkspaceSidebarOrdering.ordered(all, mode: .name, state: WorkspaceSidebarOrderingState())
            let list = WorkspaceBarList(ordered: ordered, selectedID: selected.id, isOthersOpen: isOpen)
            #expect(list.stops.filter { $0 == .workspace(selected.id) }.count == 1, "\(selected.name)")
        }
    }

    @Test("A closed group counts all of its workspaces and says how many are not on screen")
    func closedGroupCounts() {
        let beta = workspace("Beta")
        let list = WorkspaceBarList(
            ordered: [workspace("Alpha", starred: true), beta, workspace("Gamma")],
            selectedID: beta.id,
            isOthersOpen: false
        )
        #expect(names(list) == ["Alpha", "others:2", "Beta"])
        #expect(others(list)?.hiddenCount == 1)
    }

    @Test("Without a star every workspace stays in the open, and so does a lone other one")
    func noDisclosureWithoutTwoGroups() {
        let unstarred = WorkspaceBarList(
            ordered: [workspace("Alpha"), workspace("Beta"), workspace("Gamma")],
            selectedID: nil, isOthersOpen: false)
        #expect(names(unstarred) == ["Alpha", "Beta", "Gamma"])

        let starred = WorkspaceBarList(
            ordered: [workspace("Alpha", starred: true), workspace("Beta", starred: true)],
            selectedID: nil, isOthersOpen: false)
        #expect(names(starred) == ["Alpha", "Beta"])

        let lone = WorkspaceBarList(
            ordered: [workspace("Alpha", starred: true), workspace("Beta")],
            selectedID: nil, isOthersOpen: false)
        #expect(names(lone) == ["Alpha", "Beta"])

        #expect(WorkspaceBarList(ordered: [], selectedID: UUID(), isOthersOpen: false).entries.isEmpty)
    }

    @Test("The closed group carries the activity of the workspaces it hides, and only of those")
    func hiddenActivity() {
        let alpha = workspace("Alpha", starred: true)
        let beta = workspace("Beta")
        let gamma = workspace("Gamma")
        let delta = workspace("Delta")
        let activity: [UUID: WorkspaceBarActivity] = [
            alpha.id: WorkspaceBarActivity(needsYou: 5),
            beta.id: WorkspaceBarActivity(needsYou: 1),
            gamma.id: WorkspaceBarActivity(live: SidebarWorkspaceActivityCounts(running: 2, waiting: 1)),
            delta.id: WorkspaceBarActivity(unread: 3)
        ]
        let closed = WorkspaceBarList(
            ordered: [alpha, beta, gamma, delta], selectedID: beta.id, isOthersOpen: false, activity: activity)
        #expect(others(closed)?.hiddenActivity == WorkspaceBarActivity(
            live: SidebarWorkspaceActivityCounts(running: 2, waiting: 1), unread: 3))

        let open = WorkspaceBarList(
            ordered: [alpha, beta, gamma, delta], selectedID: beta.id, isOthersOpen: true, activity: activity)
        #expect(others(open)?.hiddenActivity.isEmpty == true)
    }

    @Test("Arrow keys pass through every row in order and stop at the ends")
    func arrowKeys() {
        let alpha = workspace("Alpha", starred: true)
        let beta = workspace("Beta")
        let list = WorkspaceBarList(
            ordered: [alpha, beta, workspace("Gamma")], selectedID: beta.id, isOthersOpen: false)
        #expect(list.stop(from: .workspace(alpha.id), by: 1) == .others)
        #expect(list.stop(from: .others, by: 1) == .workspace(beta.id))
        #expect(list.stop(from: .workspace(beta.id), by: 1) == .workspace(beta.id))
        #expect(list.stop(from: .workspace(alpha.id), by: -1) == .workspace(alpha.id))
        // The row the cursor was on left the list.
        #expect(list.stop(from: .workspace(UUID()), by: 1) == .workspace(alpha.id))
        #expect(WorkspaceBarList(ordered: [], selectedID: nil, isOthersOpen: false).stop(from: nil, by: 1) == nil)
    }

    // MARK: Archived

    @Test("Archived workspaces close behind one row at the end, starred or not")
    func archivedGroup() {
        let ordered = [
            workspace("Alpha", starred: true), workspace("Old", starred: true, archived: true),
            workspace("Beta"), workspace("Older", archived: true)
        ]
        let closed = WorkspaceBarList(ordered: ordered, selectedID: nil, isOthersOpen: false)
        #expect(names(closed) == ["Alpha", "Beta", "archived:2"])
        #expect(closed.inUseCount == 2)

        let open = WorkspaceBarList(ordered: ordered, selectedID: nil, isOthersOpen: false, isArchivedOpen: true)
        #expect(names(open) == ["Alpha", "Beta", "archived:2", "Old", "Older"])
        #expect(WorkspaceBarText.archived(2) == "Archived (2)")
    }

    @Test("An archived workspace is not one of the others, and does not make a group of them")
    func archivedIsNoOther() {
        let list = WorkspaceBarList(
            ordered: [workspace("Alpha", starred: true), workspace("Beta"), workspace("Old", archived: true)],
            selectedID: nil, isOthersOpen: false)
        #expect(names(list) == ["Alpha", "Beta", "archived:1"])
        #expect(others(list) == nil)
    }

    @Test("The open archived workspace is on screen while its group is closed")
    func selectedArchived() {
        let old = workspace("Old", archived: true)
        let ordered = [workspace("Alpha"), old, workspace("Older", archived: true)]
        let list = WorkspaceBarList(ordered: ordered, selectedID: old.id, isOthersOpen: false)
        #expect(names(list) == ["Alpha", "archived:2", "Old"])
        #expect(list.stop(from: .archived, by: 1) == .workspace(old.id))
        #expect(list.stop(from: .archived, by: -1) == list.stops.first)
    }

    @Test("The narrow bar shows an archived workspace only while it is open")
    func narrowBar() {
        let old = workspace("Old", archived: true)
        let ordered = [workspace("Alpha"), old]
        let elsewhere = WorkspaceBarList(
            ordered: ordered, selectedID: nil, isOthersOpen: false, isArchivedOpen: true, isNarrow: true)
        #expect(names(elsewhere) == ["Alpha"])
        let inside = WorkspaceBarList(ordered: ordered, selectedID: old.id, isOthersOpen: false, isNarrow: true)
        #expect(names(inside) == ["Alpha", "Old"])
    }

    @Test("Without archived workspaces there is no row for them, and with only those there is nothing else")
    func onlyArchived() {
        let none = WorkspaceBarList(ordered: [workspace("Alpha")], selectedID: nil, isOthersOpen: false)
        #expect(!none.stops.contains(.archived))
        let all = WorkspaceBarList(ordered: [workspace("Old", archived: true)], selectedID: nil, isOthersOpen: false)
        #expect(names(all) == ["archived:1"])
        #expect(all.inUseCount == 0)
    }

    @Test("The disclosure says its state and what it hides")
    func othersWords() {
        let hidden = WorkspaceBarActivity(needsYou: 1, unread: 1)
        #expect(WorkspaceBarText.others(16) == "Other workspaces (16)")
        #expect(WorkspaceBarText.othersValue(.init(count: 16, hiddenCount: 16, hiddenActivity: hidden, isOpen: false))
            == "Closed, 1 task needs you, 1 new result")
        #expect(WorkspaceBarText.othersValue(.init(count: 16, hiddenCount: 0, hiddenActivity: .init(), isOpen: true))
            == "Open")
    }

    @Test("A tooltip has the whole name, the folder and the counts, without empty lines")
    func tooltip() {
        #expect(WorkspaceBarText.tooltip(
            name: "Example reports", path: "~/reports", activity: WorkspaceBarActivity(needsYou: 2)
        ) == "Example reports\n~/reports\n2 tasks need you")
        #expect(WorkspaceBarText.tooltip(name: "Example reports", path: "", activity: WorkspaceBarActivity())
            == "Example reports")
    }
}
