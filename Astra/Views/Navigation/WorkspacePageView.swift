import AppKit
import SwiftData
import SwiftUI
import ASTRAModels

/// One page of the shelf: its toolbar, the strip of the task that has it, and
/// the web page.
struct WorkspacePageView: View {
    @ObservedObject var page: ShelfBrowserSession
    let store: WorkspacePageStore
    let openTask: ShelfBrowserOwner?
    let showTask: (AgentTask) -> Void

    @Environment(\.modelContext) private var modelContext
    @State private var isTechnicalDetailsExpanded = false

    var body: some View {
        let use = WorkspacePageUse(of: page, openTask: openTask, in: modelContext)
        VStack(spacing: 0) {
            WorkspacePageToolbar(
                page: page, takesFocus: { store.takeCaretRequest(of: page) }, focusPage: focusPage
            )
            Divider()
            if let use {
                TaskPageStrip(words: words(use), state: use.state, isOwn: use.isOwn) { act(on: use) }
            }
            ShelfBrowserContentView(session: page, isTechnicalDetailsExpanded: $isTechnicalDetailsExpanded) {
                WorkspaceShelfNotice(text: "Enter a URL to open a page.")
            }
            .overlay {
                if use?.isOwn == true, use?.state == .working {
                    // Only a sign: the person can still scroll and click here.
                    Rectangle()
                        .strokeBorder(Stanford.interactive, lineWidth: Stanford.strokeFocusWidth)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { store.pageAppeared(page) }
        .onDisappear { store.pageDisappeared(page) }
    }

    /// The task that has the page, while it is there.
    private var task: AgentTask? {
        TaskPages.shared.owner(of: page).flatMap { WorkspacePageUse.task($0, in: modelContext) }
    }

    private func words(_ use: WorkspacePageUse) -> TaskPageWords.Strip {
        guard use.isOwn else { return TaskPageWords.strip(ofOther: use.taskTitle, use.state) }
        return TaskPageWords.strip(
            use.state,
            activity: TaskPages.shared.activity(of: page),
            waitsForNextMessage: TaskPages.shared.waitsForNextMessage(page, isRunning: task?.status == .running)
        )
    }

    private func act(on use: WorkspacePageUse) {
        guard use.isOwn else {
            // A task that is gone has nothing to open, and no use for the page.
            if let task { showTask(task) } else { TaskPages.shared.take(page) }
            return
        }
        switch use.state {
        case .idle:
            TaskPages.shared.take(page)
        case .working:
            TaskPages.shared.takeOver(page)
            focusPage()
        case .paused, .signIn:
            // The task goes on. When its run had to stop, `TaskPageKeeper` sends
            // it a message.
            if task == nil { TaskPages.shared.take(page) } else { TaskPages.shared.giveBack(page) }
        }
    }

    private func focusPage() {
        // The controlled browser has a window of its own.
        guard !page.isUsingControlledBrowser else { return page.openExternal() }
        guard page.isWebViewLoaded else { return }
        page.webView.window?.makeFirstResponder(page.webView)
    }
}
