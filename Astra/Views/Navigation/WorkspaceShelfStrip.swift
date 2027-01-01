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

    var id: WorkspaceShelfTab { tab }

    static func items(
        of shelf: WorkspaceShelfTabs, documents: [ShelfMarkdownDocument], pageTitle: String = "", pageAddress: String = ""
    ) -> [WorkspaceShelfTabItem] {
        let names = Dictionary(grouping: shelf.documentIDs, by: fileName).mapValues(\.count)
        let loaded = Dictionary(documents.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return shelf.tabs.map { tab in
            guard let id = tab.documentID else {
                let page = tab == .browser ? pageTitle.trimmingCharacters(in: .whitespacesAndNewlines) : ""
                let title = page.isEmpty ? tab.title : page
                let help = tab == .browser && !pageAddress.isEmpty ? pageAddress : title
                return WorkspaceShelfTabItem(tab: tab, title: title, symbolName: tab.symbolName, help: help)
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
}

extension WorkspaceShelfTab {
    var title: String {
        switch self {
        case .start: "New tab"
        case .files: "Files"
        case .document(let id): (id as NSString).lastPathComponent
        case .browser: "Browser"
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
        case .browser: "globe"
        case .plan: "list.bullet.clipboard"
        case .query: "cylinder.split.1x2"
        case .appPreview: "play.rectangle"
        }
    }
}

/// The widths of the tabs. They get narrow together, and scroll when they would
/// be too narrow to read.
enum WorkspaceShelfStripLayout {
    static let tabWidths: ClosedRange<CGFloat> = 92...176
    static let newTabWidth: CGFloat = 32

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
    let actions: WorkspaceShelfStripActions

    @State private var hovered: WorkspaceShelfTab?

    var body: some View {
        HStack(spacing: 2) {
            GeometryReader { proxy in
                let showsNewTab = selected != .start
                let room = max(0, proxy.size.width - (showsNewTab ? WorkspaceShelfStripLayout.newTabWidth : 0))
                let width = WorkspaceShelfStripLayout.tabWidth(count: items.count, available: room)
                HStack(spacing: 0) {
                    // As wide as the tabs and not as the row: a scroll view takes
                    // the clicks that should move the window.
                    tabs(width: width).frame(width: min(room, width * CGFloat(items.count)))
                    if showsNewTab {
                        icon("plus", "New tab", action: actions.newTab)
                            .frame(width: WorkspaceShelfStripLayout.newTabWidth)
                    }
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
        .background(Stanford.cardBackground)
        .overlay(alignment: .bottom) { Rectangle().fill(Stanford.separator).frame(height: 1).allowsHitTesting(false) }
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
                            isAlone: items.count == 1,
                            actions: actions
                        )
                        .frame(width: width)
                        .onHover { isInside in
                            if isInside { hovered = item.tab } else if hovered == item.tab { hovered = nil }
                        }
                        .id(item.tab)
                    }
                }
                .frame(height: WorkspacePageLayout.headerHeight)
            }
            .onAppear { selected.map { proxy.scrollTo($0) } }
            .onChange(of: selected) { _, tab in tab.map { proxy.scrollTo($0) } }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Tabs of the shelf")
        .accessibilityAddTraits(.isTabBar)
    }

    private func icon(_ symbolName: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbolName)
                .font(Stanford.ui(12, weight: .semibold))
                .foregroundStyle(Stanford.textSecondary)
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
    let isAlone: Bool
    let actions: WorkspaceShelfStripActions

    /// The mark of an edited document must not wait for the pointer.
    private var showsClose: Bool { isSelected || isHovered || item.isEdited }

    var body: some View {
        HStack(spacing: 2) {
            Button { actions.select(item.tab) } label: {
                HStack(spacing: 6) {
                    Image(systemName: item.symbolName)
                        .font(Stanford.ui(11, weight: .semibold))
                        .accessibilityHidden(true)
                    Text(item.title)
                        .font(Stanford.ui(13, weight: isSelected ? .semibold : .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .foregroundStyle(isSelected ? Stanford.black : Stanford.textSecondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(item.help)
            .accessibilityLabel(item.title)
            .accessibilityValue(item.isEdited ? "Not saved" : "")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityAction(named: "Close tab") { actions.close(item.tab) }
            if showsClose { closeButton }
        }
        .padding(.leading, 10)
        .padding(.trailing, showsClose ? 4 : 8)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(isSelected ? Stanford.interactive : .clear)
                .frame(height: 2)
                .allowsHitTesting(false)
        }
        .contextMenu {
            if let path = item.tab.documentID, WorkspaceShelfFileRule.isPage(path) {
                Button("Show in Browser", systemImage: "globe") { actions.showInBrowser(item.tab) }
                Divider()
            }
            Button("Close tab") { actions.close(item.tab) }
            Button("Close other tabs") { actions.closeOthers(item.tab) }
                .disabled(isAlone)
        }
    }

    private var closeButton: some View {
        let showsMark = item.isEdited && !isHovered
        return Button { actions.close(item.tab) } label: {
            Image(systemName: showsMark ? "circle.fill" : "xmark")
                .font(Stanford.ui(showsMark ? 7 : 9, weight: .bold))
                .foregroundStyle(showsMark ? Stanford.interactive : Stanford.textSecondary)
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
                .foregroundStyle(isShown ? Stanford.interactive : Stanford.black)
                .frame(width: 32, height: 30)
                .background(
                    isShown ? Stanford.interactive.opacity(Stanford.fillSoft) : .clear,
                    in: RoundedRectangle(cornerRadius: Stanford.radiusMedium)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut("i", modifiers: [.command, .option])
        .help("\(title) (⌥⌘I)")
        .accessibilityLabel(title)
    }
}
