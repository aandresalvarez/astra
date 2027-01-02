import SwiftUI
import ASTRAModels

/// The first line in the box of an open task: the page that the task has, or
/// the one on screen that it could have.
///
/// A view of its own, so that what happens on the page does not run the
/// composer and the conversation above it again.
struct TaskPageComposerLine: View {
    let task: AgentTask
    /// Set for a fork that shares its files with another task. It takes no
    /// message while that one runs.
    let sharedWorktreeRoot: String?

    @Environment(\.workspacePages) private var pages

    var body: some View {
        if let pages, task.isLive, Self.fits(task.workspace, pages.owner) {
            line(pages, owner: ShelfBrowserOwner(task))
        }
    }

    @ViewBuilder
    private func line(_ pages: WorkspacePageContext, owner: ShelfBrowserOwner) -> some View {
        let own = TaskPages.shared.page(of: owner) ?? promised(pages.shownPage, to: owner)
        let state = TaskPageChipState.resolve(
            given: own.map { TaskPages.shared.state(of: $0, isRunning: task.status == .running) },
            canOffer: canOffer(pages.shownPage, to: owner)
        )
        if let state, let page = own ?? pages.shownPage {
            TaskPageChip(
                page: page, state: state,
                onOpen: { if state.isGiven { pages.show(page) } else { pages.store.give(page, to: owner) } },
                onRemove: { TaskPages.shared.take(page) }
            )
            .inComposerLine()
        }
    }

    /// The task gets it in a moment, and the person can still say no.
    private func promised(_ page: ShelfBrowserSession?, to owner: ShelfBrowserOwner) -> ShelfBrowserSession? {
        page.flatMap { TaskPages.shared.nextOwner(of: $0) == owner ? $0 : nil }
    }

    private func canOffer(_ page: ShelfBrowserSession?, to owner: ShelfBrowserOwner) -> Bool {
        // A closed task loses its page at once. It opens again with a message.
        guard let page, !task.isDone, TaskPages.shared.canGive(page, to: owner) else { return false }
        return sharedWorktreeRoot.map {
            TaskForkPolicyService.readOnlyReason(for: task, sharedWorktreeRoot: $0) == nil
        } ?? true
    }

    /// The shelf holds the pages of one workspace, and they stay there.
    static func fits(_ workspace: Workspace?, _ owner: ShelfFilesOwner) -> Bool {
        ShelfFilesOwner(id: workspace?.id, ownerID: workspace?.persistentModelID) == owner
    }
}

/// The same line in the box for a new task. The page waits for the task: it has
/// it from its first run on.
struct NewTaskPageComposerLine: View {
    let workspace: Workspace?

    @Environment(\.workspacePages) private var pages

    var body: some View {
        if let pages, TaskPageComposerLine.fits(workspace, pages.owner) {
            NewTaskPageChip(store: pages.store, pages: pages)
        }
    }
}

private struct NewTaskPageChip: View {
    @ObservedObject var store: WorkspacePageStore
    let pages: WorkspacePageContext

    var body: some View {
        let draft = store.draft(of: pages.owner)
        // A page that a task has stays with it: the person takes it back there.
        let state = TaskPageChipState.resolve(
            given: draft == nil ? nil : .idle,
            canOffer: pages.shownPage.map {
                TaskPages.shared.owner(of: $0) == nil && TaskPages.shared.nextOwner(of: $0) == nil
            } ?? false
        )
        if let state, let page = draft ?? pages.shownPage {
            TaskPageChip(
                page: page, state: state,
                onOpen: { if state.isGiven { pages.show(page) } else { store.setDraft(page, of: pages.owner) } },
                onRemove: { store.setDraft(nil, of: pages.owner) }
            )
            .inComposerLine()
        }
    }
}

private extension View {
    /// The space below is the top padding of what follows, the attachments or
    /// the text, so the box needs no other measures while the chip is there.
    func inComposerLine() -> some View {
        padding(.horizontal, TaskComposerPresentation.inputHorizontalPadding)
            .padding(.top, TaskComposerPresentation.pageLineTopPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
