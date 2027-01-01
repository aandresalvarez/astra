import Foundation

/// What a tab of the shelf shows. The shelf has each of these once, so it is
/// also the identity of the tab. Only pages and documents can be several.
enum WorkspaceShelfTab: Hashable, Identifiable, Sendable {
    /// "New tab": the page to open something from.
    case start
    /// The tree of the workspace.
    case files
    /// One open document. The value is `ShelfMarkdownDocument.id`, its path.
    case document(String)
    /// One page of the browser. `WorkspacePageStore` has the page itself.
    case page(UUID)
    /// Plan and Query follow the open task.
    case plan
    case query
    /// The app that App Studio builds.
    case appPreview

    var id: Self { self }

    /// The shelf item of today's navigation that shows the same. "New tab" has
    /// none, so an open shelf does not always have an active item.
    var canvasItem: WorkspaceCanvasItem? {
        switch self {
        case .start: nil
        case .files, .document: .markdown
        case .page: .browser
        case .plan: .plan
        case .query: .query
        case .appPreview: .appPreview
        }
    }

    /// Nil for the browser: which of the pages it means is for the shelf to say,
    /// and there can be none yet (`WorkspaceShelfTabs.lastPage`).
    init?(canvasItem: WorkspaceCanvasItem) {
        switch canvasItem {
        case .markdown: self = .files
        case .browser: return nil
        case .plan: self = .plan
        case .query: self = .query
        case .appPreview: self = .appPreview
        }
    }

    var documentID: String? {
        if case .document(let id) = self { id } else { nil }
    }

    var pageID: UUID? {
        if case .page(let id) = self { id } else { nil }
    }
}

/// The shelf of one workspace: its tabs, the selected one, and whether the
/// person shows it. Hiding the shelf keeps the tabs.
struct WorkspaceShelfTabs: Equatable {
    private(set) var tabs: [WorkspaceShelfTab] = []
    /// Set whenever there are tabs, also while the shelf is hidden.
    private(set) var selected: WorkspaceShelfTab? {
        didSet { if let id = selected?.pageID { latestPage = id } }
    }
    private(set) var isOpen = false
    /// Documents that have a tab and no text yet: the file is still being read,
    /// or another one took its place in the reader. `reconcile` keeps them.
    private(set) var pendingDocuments: Set<String> = []
    private var beforePreview: BeforePreview?
    private var latestPage: UUID?
    /// The page that opened each page that did not come from the person.
    private var openers: [UUID: UUID] = [:]

    private struct BeforePreview: Equatable {
        let selected: WorkspaceShelfTab?
        let isOpen: Bool
    }

    /// The item that is on screen, or nil with a hidden shelf and on "New tab".
    var canvasItem: WorkspaceCanvasItem? { isOpen ? selected?.canvasItem : nil }
    var hasBrowser: Bool { tabs.contains { $0.pageID != nil } }
    var documentIDs: [String] { tabs.compactMap(\.documentID) }
    var pageIDs: [UUID] { tabs.compactMap(\.pageID) }
    /// The page that the person saw last, for the callers that ask for "the
    /// browser".
    var lastPage: UUID? {
        let pages = pageIDs
        return latestPage.flatMap { pages.contains($0) ? $0 : nil } ?? pages.last
    }

    // MARK: The shelf

    /// Shows the tabs as they were, or "New tab" when there is none.
    mutating func show() {
        if tabs.isEmpty { insert(.start) }
        isOpen = true
    }

    mutating func hide() { isOpen = false }

    // MARK: Tabs

    /// Opens `tab`, or selects it when it is there. The selected "New tab"
    /// becomes what the person opens in it.
    mutating func open(_ tab: WorkspaceShelfTab) {
        if tab == .appPreview, !tabs.contains(tab) {
            beforePreview = BeforePreview(selected: selected, isOpen: isOpen)
        }
        let isFromStart = selected == .start && tab != .start
        if tabs.contains(tab) {
            if isFromStart { tabs.removeAll { $0 == .start } }
        } else if isFromStart, let index = tabs.firstIndex(of: .start) {
            tabs[index] = tab
        } else {
            tabs.append(tab)
        }
        selected = tab
        isOpen = true
    }

    /// `isLoaded` says whether the session already has the document.
    mutating func openDocument(_ id: String, isLoaded: Bool) {
        if !isLoaded { pendingDocuments.insert(id) }
        open(.document(id))
    }

    /// A link of `opener` asked for a window. Its tab stands beside the page it
    /// came from. A page in the background does not take the selection from the
    /// person, and does not open the shelf.
    mutating func openPage(_ id: UUID, from opener: UUID) {
        let tab = WorkspaceShelfTab.page(id)
        guard !tabs.contains(tab) else { return }
        guard let index = tabs.firstIndex(of: .page(opener)) else { return insert(tab) }
        tabs.insert(tab, at: index + 1)
        openers[id] = opener
        if selected == .page(opener) { selected = tab }
    }

    mutating func select(_ tab: WorkspaceShelfTab) {
        if tabs.contains(tab) { selected = tab }
    }

    /// The next tab takes the place of a selected one, except after a page that
    /// another one opened: the person comes back to that one. Without tabs there
    /// is nothing to show, so the shelf closes with the last one.
    mutating func close(_ closing: [WorkspaceShelfTab]) {
        remove(where: closing.contains)
    }

    /// The policy took this kind away. Only its tabs go.
    mutating func drop(_ item: WorkspaceCanvasItem) {
        let before = item == .appPreview && selected == .appPreview ? beforePreview : nil
        remove { $0.canvasItem == item }
        guard let before else { return }
        // App Studio opened the shelf by itself, so it leaves it as it found it.
        if let previous = before.selected, tabs.contains(previous) { selected = previous }
        if !before.isOpen { isOpen = false }
    }

    /// Follows the documents of the session: one that it opened gets a tab, and
    /// one that it closed loses its tab. It never opens the shelf and never
    /// takes the selection from the person.
    mutating func reconcile(documents: [String]) {
        let loaded = Set(documents)
        pendingDocuments.subtract(loaded)
        let kept = loaded.union(pendingDocuments)
        remove { tab in tab.documentID.map { !kept.contains($0) } ?? false }
        for id in documents where !tabs.contains(.document(id)) { insert(.document(id)) }
    }

    /// The document is not being read any more. Its tab stays, and selecting it
    /// reads the file again.
    var selectedPendingDocument: String? {
        selected?.documentID.flatMap { pendingDocuments.contains($0) ? $0 : nil }
    }

    private mutating func insert(_ tab: WorkspaceShelfTab) {
        tabs.append(tab)
        if selected == nil { selected = tab }
    }

    private mutating func remove(where isGone: (WorkspaceShelfTab) -> Bool) {
        let index = selected.flatMap(tabs.firstIndex(of:))
        let gone = tabs.filter(isGone)
        guard !gone.isEmpty else { return }
        // The place that the selected tab has among the ones that stay.
        let place = index.map { tabs[..<$0].filter { !isGone($0) }.count } ?? 0
        let opener = selected?.pageID.flatMap { openers[$0] }.map(WorkspaceShelfTab.page)
        tabs.removeAll(where: isGone)
        pendingDocuments.subtract(gone.compactMap(\.documentID))
        gone.compactMap(\.pageID).forEach { openers[$0] = nil }
        if gone.contains(.appPreview) { beforePreview = nil }
        if let selected, !tabs.contains(selected) {
            if let opener, tabs.contains(opener) {
                self.selected = opener
            } else {
                self.selected = tabs.isEmpty ? nil : tabs[min(place, tabs.count - 1)]
            }
        }
        if tabs.isEmpty { isOpen = false }
    }
}
