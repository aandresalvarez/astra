import Foundation
import Testing
import ASTRAModels
@testable import ASTRA

@Suite("Workspace bar list")
struct WorkspaceBarListTests {
    private func workspace(_ name: String, starred: Bool = false) -> Workspace {
        let workspace = Workspace(name: name, primaryPath: "/tmp/example/\(name)")
        workspace.isStarred = starred
        return workspace
    }

    private func names(_ list: WorkspaceBarList) -> [String] {
        list.entries.map { entry in
            switch entry {
            case .workspace(let workspace): workspace.name
            case .others(let others): "others:\(others.count)"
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
