import SwiftUI

/// What the strip draws for one tab.
struct WorkspaceShelfTabItem: Equatable, Identifiable {
    let tab: WorkspaceShelfTab
    var title: String
    var symbolName: String
    /// The whole name, for the tooltip.
    var help: String
    /// A document with text that is not saved.
    var isEdited = false
    /// A page without an address, so there is nothing to load again.
    var isEmptyPage = false
    /// The task that has this page.
    var use: WorkspacePageUse?

    var id: WorkspaceShelfTab { tab }

    static func items(
        of shelf: WorkspaceShelfTabs, documents: [ShelfMarkdownDocument],
        pageName: (UUID) -> WorkspacePageNames.Name = { _ in .init() },
        pageUse: (UUID) -> WorkspacePageUse? = { _ in nil }
    ) -> [WorkspaceShelfTabItem] {
        let names = Dictionary(grouping: shelf.documentIDs, by: fileName).mapValues(\.count)
        let loaded = Dictionary(documents.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return shelf.tabs.map { tab in
            if let id = tab.pageID {
                let page = pageName(id)
                let title = BrowserPageName.text(title: page.title, address: page.address)
                let isEmpty = WorkspacePageAddress.isBlank(page.address)
                return WorkspaceShelfTabItem(
                    tab: tab, title: title, symbolName: tab.symbolName,
                    help: isEmpty ? title : WorkspacePageAddress.help(for: page.address),
                    isEmptyPage: isEmpty, use: pageUse(id)
                )
            }
            guard let id = tab.documentID else {
                return WorkspaceShelfTabItem(tab: tab, title: tab.title, symbolName: tab.symbolName, help: tab.title)
            }
            let name = fileName(id)
            let folder = fileName((id as NSString).deletingLastPathComponent)
            return WorkspaceShelfTabItem(
                tab: tab,
                // Two files with one name are told apart by their folders.
                title: names[name, default: 0] > 1 && !folder.isEmpty ? "\(name) (\(folder))" : name,
                symbolName: loaded[id]?.kind.systemImage ?? tab.symbolName,
                help: (id as NSString).abbreviatingWithTildeInPath,
                isEdited: loaded[id]?.isDirty == true
            )
        }
    }

    private static func fileName(_ path: String) -> String { (path as NSString).lastPathComponent }

    /// What VoiceOver says after the name.
    var accessibilityValue: String { isEdited ? "Not saved" : use?.tabValue ?? "" }

    /// "Close other tabs" closes this one too.
    var closesWithOthers: Bool { use?.isInUse != true }
}

extension WorkspaceShelfTab {
    static let pageSymbolName = "globe"

    var title: String {
        switch self {
        case .start: "New tab"
        case .files: "Files"
        case .document(let id): (id as NSString).lastPathComponent
        case .page: BrowserPageName.text(title: "", address: "")
        case .plan: "Plan"
        case .query: "Query"
        case .appPreview: "Preview"
        }
    }

    var symbolName: String {
        switch self {
        case .start: "plus"
        case .files: "folder"
        case .document: "doc.text"
        case .page: Self.pageSymbolName
        case .plan: "list.bullet.clipboard"
        case .query: "cylinder.split.1x2"
        case .appPreview: "play.rectangle"
        }
    }
}

/// The widths of the tabs. They get narrow together, and scroll when they would
/// be too narrow to read.
enum WorkspaceShelfStripLayout {
    static let tabWidths: ClosedRange<CGFloat> = 92...196
    static let newTabWidth: CGFloat = 42

    static func tabWidth(count: Int, available: CGFloat) -> CGFloat {
        let share = available / CGFloat(max(count, 1))
        return min(max(share, tabWidths.lowerBound), tabWidths.upperBound)
    }
}

@MainActor
struct WorkspaceShelfStripActions {
    var select: (WorkspaceShelfTab) -> Void
    var close: (WorkspaceShelfTab) -> Void
    var closeOthers: (WorkspaceShelfTab) -> Void
    var newTab: () -> Void
    /// Only for a document that the browser can show.
    var showInBrowser: (WorkspaceShelfTab) -> Void
    /// Only for a page.
    var reload: (WorkspaceShelfTab) -> Void
    var toggleWide: () -> Void
    var hide: () -> Void
}

/// The tabs of the shelf, on the line of the header row.
struct WorkspaceShelfStrip: View {
    let items: [WorkspaceShelfTabItem]
    let selected: WorkspaceShelfTab?
    let isWide: Bool
    /// What is under a wide shelf: the task, or a page of the workspace.
    let isTaskOpen: Bool
    /// The tab that a question stands under.
    var asked: WorkspaceShelfTab?
    let actions: WorkspaceShelfStripActions

    @State private var hovered: WorkspaceShelfTab?

    var body: some View {
        HStack(spacing: 2) {
            GeometryReader { proxy in
                let showsNewTab = selected != .start
                // The feet of the first and the last tab are outside them.
                let feet = 2 * WorkspaceFrameLayout.jointRadius
                let room = max(0, proxy.size.width - feet - (showsNewTab ? WorkspaceShelfStripLayout.newTabWidth : 0))
                let width = WorkspaceShelfStripLayout.tabWidth(count: items.count, available: room)
                HStack(spacing: 0) {
                    if showsNewTab {
                        HStack(spacing: 5) {
                            WorkspaceFrameRule()
                            icon("plus", "New tab", size: 15, action: actions.newTab)
                        }
                        .frame(width: WorkspaceShelfStripLayout.newTabWidth, alignment: .leading)
                    }
                    // As wide as the tabs and not as the row: a scroll view takes
                    // the clicks that should move the window.
                    tabs(width: width).frame(width: min(room, width * CGFloat(items.count)) + feet)
                }
                .frame(height: proxy.size.height)
            }
            icon(
                isWide ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                isWide ? (isTaskOpen ? "Show the task again" : "Show the page again") : "Use the whole window",
                action: actions.toggleWide
            )
            WorkspaceShelfToggle(isShown: true, action: actions.hide)
        }
        .padding(.leading, 8)
        .padding(.trailing, 14)
        .frame(height: WorkspacePageLayout.headerHeight)
        .background { WorkspaceShellDragArea() }
        .workspaceFrameRow()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Shelf")
    }

    private func tabs(width: CGFloat) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(items) { item in
                        WorkspaceShelfTabView(
                            item: item,
                            isSelected: item.tab == selected,
                            isHovered: item.tab == hovered,
                            canCloseOthers: items.contains { $0.tab != item.tab && $0.closesWithOthers },
                            actions: actions
                        )
                        .anchorPreference(key: WorkspaceShelfClosingSpot.self, value: .bounds) {
                            item.tab == asked ? $0 : nil
                        }
                        .frame(width: width)
                        .onHover { isInside in
                            if isInside { hovered = item.tab } else if hovered == item.tab { hovered = nil }
                        }
                        .zIndex(item.tab == selected ? 1 : 0)
                        .id(item.tab)
                    }
                }
                .padding(.horizontal, WorkspaceFrameLayout.jointRadius)
                .frame(height: WorkspacePageLayout.headerHeight)
            }
            .onAppear { selected.map { proxy.scrollTo($0) } }
            .onChange(of: selected) { _, tab in tab.map { proxy.scrollTo($0) } }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Tabs of the shelf")
        .accessibilityAddTraits(.isTabBar)
    }

    private func icon(_ symbolName: String, _ help: String, size: CGFloat = 13, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbolName)
                .font(Stanford.ui(size, weight: .medium))
                .foregroundStyle(Stanford.black)
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}

private struct WorkspaceShelfTabView: View {
    let item: WorkspaceShelfTabItem
    let isSelected: Bool
    let isHovered: Bool
    let canCloseOthers: Bool
    let actions: WorkspaceShelfStripActions

    @Environment(\.workspaceBarContentScheme) private var contentScheme

    /// The mark of an edited document must not wait for the pointer.
    private var showsClose: Bool { isSelected || isHovered || item.isEdited }

    var body: some View {
        HStack(spacing: 2) {
            Button { actions.select(item.tab) } label: {
                HStack(spacing: 6) {
                    // The name says enough on the tab that is open.
                    if item.use != nil || !isSelected { sign }
                    Text(item.title)
                        .font(Stanford.ui(isSelected ? 15 : 13, weight: isSelected ? .bold : .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .foregroundStyle(isSelected ? Stanford.black : Stanford.workspaceFrameSecondaryText)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(item.help)
            .accessibilityLabel(item.title)
            .accessibilityValue(item.accessibilityValue)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityAction(named: "Close tab") { actions.close(item.tab) }
            if showsClose { closeButton }
        }
        .padding(.leading, isSelected ? 16 : 10)
        .padding(.trailing, showsClose ? (isSelected ? 8 : 4) : 8)
        .padding(.top, WorkspaceFrameLayout.tabTopInset)
        .background {
            Group {
                if isSelected {
                    WorkspaceJoinedTabShape().fill(Stanford.workspaceShelfBackground)
                } else if isHovered {
                    RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
                        .fill(Color.primary.opacity(Stanford.fillTint))
                        .padding(.bottom, WorkspaceFrameLayout.tabTopInset)
                }
            }
            .padding(.top, WorkspaceFrameLayout.tabTopInset)
        }
        // The selected tab is a piece of the shelf, and not of the frame.
        .environment(\.colorScheme, isSelected ? contentScheme : .dark)
        .appContextMenu {
            if let path = item.tab.documentID, WorkspaceShelfFileRule.isPage(path) {
                Button("Show in Browser", systemImage: "globe") { actions.showInBrowser(item.tab) }
                MenuDivider()
            }
            if item.tab.pageID != nil {
                Button("Reload", systemImage: "arrow.clockwise") { actions.reload(item.tab) }.disabled(item.isEmptyPage)
                MenuDivider()
            }
            Button("Close tab", systemImage: "xmark") { actions.close(item.tab) }
            Button("Close other tabs", systemImage: "xmark.rectangle") { actions.closeOthers(item.tab) }
                .disabled(!canCloseOthers)
        }
    }

    /// The page of a task has the sign of the agent in place of its own.
    @ViewBuilder
    private var sign: some View {
        if let use = item.use {
            TaskPageMark(state: use.state, isOwn: use.isOwn, size: 11)
        } else {
            Image(systemName: item.symbolName)
                .font(Stanford.ui(11, weight: .semibold))
                .accessibilityHidden(true)
        }
    }

    private var closeButton: some View {
        let showsMark = item.isEdited && !isHovered
        return Button { actions.close(item.tab) } label: {
            Image(systemName: showsMark ? "circle.fill" : "xmark")
                .font(Stanford.ui(showsMark ? 10 : 11, weight: showsMark ? .bold : .semibold))
                .foregroundStyle(showsMark ? Stanford.workspaceAccent : isSelected ? Stanford.black : Stanford.textSecondary)
                .frame(width: 20, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(item.isEdited ? "Close \(item.title). It has changes that are not saved." : "Close \(item.title)")
        .accessibilityLabel("Close \(item.title)")
    }
}

/// Shows and hides the shelf. It stands in the same place on every page: at the
/// end of the header row, and at the end of the strip while the shelf is open.
/// There is one at a time, so the shortcut has one owner.
struct WorkspaceShelfToggle: View {
    let isShown: Bool
    let action: () -> Void

    private var title: String { isShown ? "Hide shelf" : "Show shelf" }

    var body: some View {
        Button(action: action) {
            Image(systemName: "sidebar.right")
                .font(Stanford.ui(15, weight: .medium))
                .foregroundStyle(Stanford.black)
                .frame(width: 32, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut("i", modifiers: [.command, .option])
        .help("\(title) (⌥⌘I)")
        .accessibilityLabel(title)
    }
}
