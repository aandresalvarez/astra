import SwiftUI

/// The tabs that the person asked to close, with the text that is not saved.
struct WorkspaceShelfClosing: Equatable {
    struct Edited: Equatable {
        let id: String
        let title: String
    }

    let tab: WorkspaceShelfTab
    /// "Close other tabs": `tab` is the one that stays.
    let closesOthers: Bool
    let edited: [Edited]

    init(
        _ tab: WorkspaceShelfTab, closesOthers: Bool = false,
        in shelf: WorkspaceShelfTabs, documents: [ShelfMarkdownDocument]
    ) {
        self.tab = tab
        self.closesOthers = closesOthers
        let closing = Set(shelf.tabs.filter { ($0 == tab) != closesOthers }.compactMap(\.documentID))
        edited = documents.filter { closing.contains($0.id) && $0.isDirty }.map { Edited(id: $0.id, title: $0.title) }
    }

    var question: String {
        edited.count == 1
            ? "Save your changes to “\(edited[0].title)”?"
            : "Save your changes to \(edited.count) files?"
    }
}

@MainActor
struct WorkspaceShelfActions {
    var select: (WorkspaceShelfTab) -> Void
    /// After the question about text that is not saved.
    var close: (WorkspaceShelfTab) -> Void
    var closeOthers: (WorkspaceShelfTab) -> Void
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
    /// For the name of its tab.
    let browser: ShelfBrowserSession
    let actions: WorkspaceShelfActions
    @ViewBuilder let page: (WorkspaceShelfTab) -> Page

    @State private var pendingClosing: WorkspaceShelfClosing?

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceShelfStripFollower(documents: documents, browser: browser) {
                WorkspaceShelfStrip(
                    items: WorkspaceShelfTabItem.items(
                        of: shelf, documents: documents.documents, pageTitle: browser.pageTitle, pageAddress: browser.currentURL
                    ),
                    selected: shelf.selected,
                    isWide: isWide,
                    isTaskOpen: isTaskOpen,
                    actions: WorkspaceShelfStripActions(
                        select: actions.select,
                        close: { close(WorkspaceShelfClosing($0, in: shelf, documents: documents.documents)) },
                        closeOthers: {
                            close(WorkspaceShelfClosing($0, closesOthers: true, in: shelf, documents: documents.documents))
                        },
                        newTab: actions.newTab,
                        showInBrowser: actions.showInBrowser,
                        toggleWide: actions.toggleWide,
                        hide: actions.hide
                    )
                )
            }
            ZStack {
                if let tab = shelf.selected { page(tab).id(tab) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Stanford.canvasBackground)
        .alert(
            pendingClosing?.question ?? "",
            isPresented: Binding(get: { pendingClosing != nil }, set: { if !$0 { pendingClosing = nil } }),
            presenting: pendingClosing
        ) { closing in
            Button("Save") { saveAndClose(closing) }
            Button("Don’t save", role: .destructive) { finish(closing) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("If you don’t save them, they are lost.")
        }
    }

    private func close(_ closing: WorkspaceShelfClosing) {
        if closing.edited.isEmpty { finish(closing) } else { pendingClosing = closing }
    }

    /// A file that cannot be written keeps its tab, and shows why.
    private func saveAndClose(_ closing: WorkspaceShelfClosing) {
        if let failed = closing.edited.first(where: { !actions.save($0.id) }) {
            actions.select(.document(failed.id))
        } else {
            finish(closing)
        }
    }

    private func finish(_ closing: WorkspaceShelfClosing) {
        if closing.closesOthers { actions.closeOthers(closing.tab) } else { actions.close(closing.tab) }
    }
}

/// Follows the documents and the page for the names of the tabs. Apart, so that
/// a letter does not build the selected tab again.
private struct WorkspaceShelfStripFollower<Strip: View>: View {
    @ObservedObject var documents: ShelfMarkdownSession
    @ObservedObject var browser: ShelfBrowserSession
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
