import Foundation

/// The tabs that the person asked to close, and what ASTRA asks before that.
struct WorkspaceShelfClosing: Equatable {
    struct Edited: Equatable {
        let id: String
        let title: String
    }

    enum Question: Equatable {
        /// A task works in this page, or waits at it.
        case pageInUse(UUID)
        /// Text that is not saved.
        case unsaved
    }

    let tab: WorkspaceShelfTab
    /// "Close other tabs": `tab` is the one that stays.
    let closesOthers: Bool
    /// What closes. "Close other tabs" leaves the pages that a task is using:
    /// one menu item must not stop several tasks.
    let tabs: [WorkspaceShelfTab]
    let edited: [Edited]
    /// One at a time. A page has no text to save and a document has no task, so
    /// one tab never asks for both.
    let question: Question?

    init(
        _ tab: WorkspaceShelfTab, closesOthers: Bool = false,
        in shelf: WorkspaceShelfTabs, documents: [ShelfMarkdownDocument], pagesInUse: Set<UUID> = []
    ) {
        func isInUse(_ tab: WorkspaceShelfTab) -> Bool { tab.pageID.map(pagesInUse.contains) == true }
        self.tab = tab
        self.closesOthers = closesOthers
        tabs = shelf.tabs.filter { ($0 == tab) != closesOthers && !(closesOthers && isInUse($0)) }
        let closing = Set(tabs.compactMap(\.documentID))
        edited = documents.filter { closing.contains($0.id) && $0.isDirty }.map { Edited(id: $0.id, title: $0.title) }
        if !closesOthers, isInUse(tab), let id = tab.pageID {
            question = .pageInUse(id)
        } else {
            question = edited.isEmpty ? nil : .unsaved
        }
    }

    var unsavedTitle: String {
        edited.count == 1
            ? "Save your changes to “\(edited[0].title)”?"
            : "Save your changes to \(edited.count) files?"
    }
}
