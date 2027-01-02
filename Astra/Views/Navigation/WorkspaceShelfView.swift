import SwiftData
import SwiftUI

@MainActor
struct WorkspaceShelfActions {
    var select: (WorkspaceShelfTab) -> Void
    /// After the questions about a page in use and about text that is not saved.
    var close: ([WorkspaceShelfTab]) -> Void
    var newTab: () -> Void
    var showInBrowser: (WorkspaceShelfTab) -> Void
    /// Returns whether the text is on disk now.
    var save: (_ documentID: String) -> Bool
    var toggleWide: () -> Void
    var hide: () -> Void
}

/// The shelf of a workspace: its strip, and the selected tab under it.
struct WorkspaceShelfView<Page: View>: View {
    let shelf: WorkspaceShelfTabs
    let isWide: Bool
    let isTaskOpen: Bool
    /// Owns the documents. Their tabs follow from it.
    let documents: ShelfMarkdownSession
    /// Owns the pages. Their names and the tasks that have them are in the strip.
    let pages: WorkspacePageStore
    let openTask: ShelfBrowserOwner?
    let actions: WorkspaceShelfActions
    @ViewBuilder let page: (WorkspaceShelfTab) -> Page

    @Environment(\.modelContext) private var modelContext
    /// What waits for an answer. One value, so there is never a second question.
    @State private var asking: WorkspaceShelfClosing?

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceShelfStripFollower(documents: documents, names: pages.names) {
                WorkspaceShelfStrip(
                    items: WorkspaceShelfTabItem.items(
                        of: shelf, documents: documents.documents, pageName: { pages.names[$0] }, pageUse: pageUse
                    ),
                    selected: shelf.selected,
                    isWide: isWide,
                    isTaskOpen: isTaskOpen,
                    asked: askedTab,
                    actions: stripActions
                )
            }
            ZStack {
                if let tab = shelf.selected { page(tab).id(tab) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Stanford.canvasBackground)
        .overlayPreferenceValue(WorkspaceShelfClosingSpot.self) { spot in
            GeometryReader { proxy in
                if let spot, case .pageInUse(let id) = asking?.question, let page = pages.page(id) {
                    WorkspacePageClosingQuestion(
                        page: page, openTask: openTask, tab: proxy[spot], shelfWidth: proxy.size.width,
                        closePage: {
                            asking = nil
                            actions.close([.page(id)])
                        },
                        keepOpen: { asking = nil }
                    )
                }
            }
        }
        .alert(
            asking?.unsavedTitle ?? "",
            isPresented: Binding(get: { asking?.question == .unsaved }, set: { if !$0 { asking = nil } }),
            presenting: asking
        ) { closing in
            Button("Save") { saveAndClose(closing) }
            Button("Don’t save", role: .destructive) { finish(closing) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("If you don’t save them, they are lost.")
        }
    }

    /// The question about a page stands under its tab. The other one is an alert.
    private var askedTab: WorkspaceShelfTab? {
        if case .pageInUse(let id) = asking?.question { .page(id) } else { nil }
    }

    private var stripActions: WorkspaceShelfStripActions {
        WorkspaceShelfStripActions(
            select: actions.select,
            close: { close(closing($0)) },
            closeOthers: { close(closing($0, closesOthers: true)) },
            newTab: actions.newTab,
            showInBrowser: actions.showInBrowser,
            reload: { $0.pageID.flatMap(pages.page)?.reload() },
            toggleWide: actions.toggleWide,
            hide: actions.hide
        )
    }

    private func pageUse(_ id: UUID) -> WorkspacePageUse? {
        pages.page(id).flatMap { WorkspacePageUse(of: $0, openTask: openTask, in: modelContext) }
    }

    private func closing(_ tab: WorkspaceShelfTab, closesOthers: Bool = false) -> WorkspaceShelfClosing {
        WorkspaceShelfClosing(
            tab, closesOthers: closesOthers, in: shelf, documents: documents.documents,
            pagesInUse: Set(shelf.pageIDs.filter { pageUse($0)?.isInUse == true })
        )
    }

    private func close(_ closing: WorkspaceShelfClosing) {
        if closing.question == nil { finish(closing) } else { asking = closing }
    }

    /// A file that cannot be written keeps its tab, and shows why.
    private func saveAndClose(_ closing: WorkspaceShelfClosing) {
        if let failed = closing.edited.first(where: { !actions.save($0.id) }) {
            actions.select(.document(failed.id))
        } else {
            finish(closing)
        }
    }

    private func finish(_ asked: WorkspaceShelfClosing) {
        guard asked.closesOthers else { return actions.close(asked.tabs) }
        // A task can have started to use a page while the alert was open.
        let tabs = closing(asked.tab, closesOthers: true).tabs
        // The person looks at the tab that stays, and not at a page that a task
        // keeps open.
        actions.select(asked.tab)
        actions.close(tabs)
    }
}

/// Follows the documents, the pages and the tasks for the names and the signs of
/// the tabs. Apart, so that a letter does not build the selected tab again.
private struct WorkspaceShelfStripFollower<Strip: View>: View {
    @ObservedObject var documents: ShelfMarkdownSession
    @ObservedObject var names: WorkspacePageNames
    @ViewBuilder let strip: () -> Strip

    var body: some View { strip() }
}

/// One line in the place of a tab that has nothing to show.
struct WorkspaceShelfNotice: View {
    let text: String

    var body: some View {
        Text(text)
            .font(Stanford.ui(14))
            .foregroundStyle(Stanford.textSecondary)
            .multilineTextAlignment(.center)
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Plan and Query follow the open task. Nil when there is something to show.
    static func text(for tab: WorkspaceShelfTab, hasTask: Bool, hasContent: Bool) -> String? {
        guard tab == .plan || tab == .query, !hasTask || !hasContent else { return nil }
        let name = tab == .plan ? "plan" : "query"
        return hasTask ? "This task has no \(name)." : "Open a task to see its \(name)."
    }
}
