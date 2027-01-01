import SwiftUI

/// Every capability that ASTRA has, and the ones that can be added. Each one
/// opens its page.
struct AllCapabilitiesList: View {
    let state: CapabilityPagesState
    /// Nil until they are known: the page does not say that it is empty before.
    let entries: [CapabilityEntry]?
    /// The capabilities with something that waits for the person.
    let needsYou: Set<String>
    let actions: CapabilityPageActions

    @FocusState private var isListFocused: Bool
    /// Where the arrow keys are. Nil until the keyboard comes here.
    @State private var cursor: String?

    var body: some View {
        let sections = entries.map {
            AllCapabilitiesContent.sections(from: $0, matching: state.text, needsYou: needsYou)
        } ?? []
        GeometryReader { geometry in
            ScrollViewReader { proxy in
                list(sections, columns: AllCapabilitiesLayout.columns(pageWidth: geometry.size.width))
                    // The results of a search start at the top, and so does a new visit.
                    .onChange(of: state.text) { scrollToTop(sections, proxy) }
                    .onChange(of: state.visit) {
                        cursor = nil
                        scrollToTop(sections, proxy)
                    }
                    .onChange(of: state.listFocusRequest) {
                        guard let first = sections.lazy.flatMap(\.items).first else { return }
                        isListFocused = true
                        cursor = first.id
                    }
                    .onChange(of: cursor) { if let cursor { proxy.scrollTo(cursor) } }
                    .onAppear {
                        guard let last = state.returnedFrom else { return }
                        proxy.scrollTo(last, anchor: .center)
                        guard state.returnsToKeyboard else { return }
                        isListFocused = true
                        cursor = last
                    }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(AllCapabilitiesCrumb.rootTitle)
        .accessibilityIdentifier("AllCapabilitiesPage")
    }

    private func list(_ sections: [AllCapabilitiesSection], columns: Int) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                if entries != nil, sections.isEmpty { emptyNote }
                ForEach(sections) { section in
                    AllCapabilitiesSectionView(
                        section: section, columns: columns, cursor: isListFocused ? cursor : nil, actions: actions
                    )
                }
            }
            .frame(maxWidth: WorkspacePageLayout.columnWidth, alignment: .leading)
            .padding(.horizontal, WorkspacePageLayout.horizontalPadding)
            .padding(.vertical, WorkspacePageLayout.verticalPadding)
            .frame(maxWidth: .infinity)
        }
        .focusable()
        .focused($isListFocused)
        .focusEffectDisabled()
        .onKeyPress(.downArrow) { move(.down, columns, sections) }
        .onKeyPress(.upArrow) { move(.up, columns, sections) }
        .onKeyPress(.leftArrow) { move(.left, columns, sections) }
        .onKeyPress(.rightArrow) { move(.right, columns, sections) }
        .onKeyPress(.return) {
            guard let cursor else { return .ignored }
            state.show(.capability(cursor), fromKeyboard: true)
            return .handled
        }
        .onKeyPress(keys: WorkspaceKeyViewLoop.keys, action: WorkspaceKeyViewLoop.leave)
        .onChange(of: isListFocused) { if !isListFocused { cursor = nil } }
    }

    private var emptyNote: some View {
        let text = state.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return Text(text.isEmpty ? "No capabilities yet. Use Add to get one." : "No capabilities match “\(text)”.")
            .font(Stanford.ui(15))
            .foregroundStyle(Stanford.textSecondary)
    }

    private func move(
        _ direction: AllCapabilitiesContent.Direction, _ columns: Int, _ sections: [AllCapabilitiesSection]
    ) -> KeyPress.Result {
        cursor = AllCapabilitiesContent.moved(from: cursor, direction, columns: columns, in: sections)
        return .handled
    }

    private func scrollToTop(_ sections: [AllCapabilitiesSection], _ proxy: ScrollViewProxy) {
        if let first = sections.first { proxy.scrollTo(first.id, anchor: .top) }
    }
}

enum AllCapabilitiesLayout {
    static let minimumCellWidth: CGFloat = 320
    static let columnSpacing: CGFloat = 24
    static let rowHeight: CGFloat = 76
    /// A cell shows its hover that far outside its column.
    static let cellPadding: CGFloat = 10

    /// As many as fit in the column of the page. The list and the arrow keys
    /// both count with it.
    static func columns(pageWidth: CGFloat) -> Int {
        let width = min(pageWidth - 2 * WorkspacePageLayout.horizontalPadding, WorkspacePageLayout.columnWidth)
            + 2 * cellPadding
        return max(Int((width + columnSpacing) / (minimumCellWidth + columnSpacing)), 1)
    }
}

private struct AllCapabilitiesSectionView: View {
    let section: AllCapabilitiesSection
    let columns: Int
    let cursor: String?
    let actions: CapabilityPageActions

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(section.title)
                    .font(Stanford.heading(18))
                    .foregroundStyle(Stanford.black)
                    .accessibilityAddTraits(.isHeader)
                if let detail = section.items.isEmpty ? section.emptyText : section.detail, !detail.isEmpty {
                    Text(detail)
                        .font(Stanford.ui(14))
                        .foregroundStyle(Stanford.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .id(section.id)
            if !section.items.isEmpty {
                LazyVGrid(
                    columns: Array(
                        repeating: GridItem(.flexible(), spacing: AllCapabilitiesLayout.columnSpacing), count: columns
                    ),
                    alignment: .leading, spacing: 4
                ) {
                    ForEach(section.items) { item in
                        AllCapabilitiesCell(item: item, isFocused: cursor == item.id, actions: actions).id(item.id)
                    }
                }
                .padding(.horizontal, -AllCapabilitiesLayout.cellPadding)
            }
        }
    }
}

/// One capability: its logo, what it does, and where it is used.
private struct AllCapabilitiesCell: View {
    let item: AllCapabilitiesItem
    let isFocused: Bool
    let actions: CapabilityPageActions
    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Stanford.radiusLarge, style: .continuous)
        HStack(spacing: 12) {
            Button { actions.show(.capability(item.id)) } label: {
                HStack(spacing: 14) {
                    CapabilityLogoTile(item.logo)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.name).font(Stanford.ui(15, weight: .semibold))
                        Text(item.summary).font(Stanford.ui(14))
                        Text(item.line).font(Stanford.ui(13)).foregroundStyle(Stanford.textSecondary)
                    }
                    .foregroundStyle(Stanford.black)
                    .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("\(item.name)\n\(item.summary)")
            .accessibilityLabel(item.name)
            .accessibilityValue(
                [item.summary, item.line, item.mark.accessibilityText].compactMap { $0 }.joined(separator: ". ")
            )
            mark
        }
        .padding(.horizontal, AllCapabilitiesLayout.cellPadding)
        .frame(height: AllCapabilitiesLayout.rowHeight)
        .background(Color.primary.opacity(isHovered ? 0.05 : 0), in: shape)
        .overlay {
            if isFocused { shape.strokeBorder(Stanford.focusRing, lineWidth: Stanford.strokeFocusWidth) }
        }
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
    }

    private var plus: some View {
        Image(systemName: "plus")
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(Stanford.black)
            .frame(width: 30, height: 30)
            .contentShape(Rectangle())
    }

    @ViewBuilder
    private var mark: some View {
        switch item.mark {
        case .none:
            EmptyView()
        case .setUp:
            Button { actions.show(.newConnection(of: item.id)) } label: { plus }
                .buttonStyle(.plain)
                .help("Add \(item.name)")
                .accessibilityLabel("Add \(item.name)")
        case .turnOn:
            CapabilityTurnOnMenu(workspaces: actions.workspaces, onChoose: { actions.turnOn(item.id, $0) }) { plus }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .help("Turn on \(item.name) in a workspace")
                .accessibilityLabel("Turn on \(item.name) in a workspace")
        case .newVersion:
            CapabilityBadge("New version", style: .accent).accessibilityHidden(true)
        case .needsYou:
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Stanford.statusWarn)
                .help("Needs you")
                .accessibilityHidden(true)
        }
    }
}

private extension AllCapabilitiesItem.Mark {
    var accessibilityText: String? {
        switch self {
        case .none, .setUp, .turnOn: nil
        case .newVersion: "New version"
        case .needsYou: "Needs you"
        }
    }
}
