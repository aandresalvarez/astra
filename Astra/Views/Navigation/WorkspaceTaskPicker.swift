import AppKit
import SwiftData
import SwiftUI
import ASTRACore

/// The list under the task title: the tasks of the workspace, with a search
/// field. Arrows move, Return opens, Escape and a click outside close it.
struct WorkspaceTaskPicker: View {
    static let width: CGFloat = 440
    private static let listHeight: CGFloat = 460

    let workspaceName: String
    let onOpenTask: (PersistentIdentifier) -> Void
    let onShowBoard: () -> Void
    let onClose: () -> Void
    @State private var state: WorkspaceTaskPickerState
    @FocusState private var isSearchFocused: Bool

    init(
        workspaceName: String,
        initialState: WorkspaceTaskPickerState,
        onOpenTask: @escaping (PersistentIdentifier) -> Void,
        onShowBoard: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        self.workspaceName = workspaceName
        self.onOpenTask = onOpenTask
        self.onShowBoard = onShowBoard
        self.onClose = onClose
        _state = State(initialValue: initialState)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            searchField
            Divider()
            list
            Divider()
            boardRow
        }
        .frame(width: Self.width)
        .onAppear { isSearchFocused = true }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Tasks in \(workspaceName)")
    }

    // MARK: Search

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(Stanford.ui(13))
                .foregroundStyle(Stanford.textSecondary)
            TextField(
                "Find a task in \(workspaceName)",
                text: Binding(get: { state.query }, set: { state.setQuery($0) })
            )
            .textFieldStyle(.plain)
            .font(Stanford.menuFont)
            .focused($isSearchFocused)
            .onSubmit(openSelection)
            .onKeyPress(.downArrow) { move(by: 1) }
            .onKeyPress(.upArrow) { move(by: -1) }
            .onKeyPress(.escape) {
                guard !isComposing else { return .ignored }
                onClose()
                return .handled
            }
            .accessibilityLabel("Find a task")
            .accessibilityIdentifier("WorkspaceTaskPickerSearch")
        }
        .padding(.horizontal, MenuLayout.contentInset)
        .frame(height: MenuLayout.searchHeight)
    }

    private func move(by offset: Int) -> KeyPress.Result {
        guard !isComposing else { return .ignored }
        state.moveSelection(by: offset)
        return .handled
    }

    /// While an input method composes, the arrows and Escape belong to it.
    private var isComposing: Bool {
        (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() ?? false
    }

    private func openSelection() {
        switch state.selection {
        case .task(let id): onOpenTask(id)
        case .board: onShowBoard()
        case nil: break
        }
    }

    // MARK: Rows

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(state.sections) { section in
                        MenuHeader(section.group.title)
                        ForEach(section.entries) { entry in
                            WorkspaceTaskPickerRow(
                                entry: entry,
                                isSelected: state.selection == .task(entry.id)
                            ) { onOpenTask(entry.id) }
                            .id(WorkspaceTaskPickerState.Selection.task(entry.id))
                        }
                    }
                    if state.sections.isEmpty {
                        Text(state.searchText.isEmpty ? "No open tasks." : "No tasks match “\(state.searchText)”.")
                            .font(Stanford.menuFont)
                            .foregroundStyle(Stanford.textSecondary)
                            .padding(MenuLayout.rowInset)
                    }
                }
                .padding(.horizontal, MenuLayout.padding)
                .padding(.bottom, MenuLayout.padding)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: Self.listHeight)
            .onAppear { scrollToSelection(proxy) }
            .onChange(of: state.selection) { scrollToSelection(proxy) }
        }
    }

    private func scrollToSelection(_ proxy: ScrollViewProxy) {
        guard let selection = state.selection, selection != .board else { return }
        proxy.scrollTo(selection)
    }

    private var boardRow: some View {
        let isSelected = state.selection == .board
        return Button(action: onShowBoard) {
            Text("Show the board")
                .font(Stanford.ui(13, weight: .semibold))
                .foregroundStyle(Stanford.workspaceAccent)
                .menuRow(isSelected: isSelected)
        }
        .buttonStyle(.plain)
        .padding(MenuLayout.padding)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct WorkspaceTaskPickerRow: View {
    let entry: WorkspaceTaskPickerEntry
    /// The row Return opens. The pointer has its own, lighter mark: the list
    /// scrolls under a pointer that rests on it, and the arrows must win.
    let isSelected: Bool
    let open: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: MenuLayout.iconSpacing) {
                Image(systemName: entry.state.symbolName)
                    .font(Stanford.menuIconFont)
                    .foregroundStyle(entry.state.color)
                    .frame(width: MenuLayout.iconWidth)
                Text(entry.title)
                    .font(entry.hasNewResult ? Stanford.menuFont.weight(.semibold) : Stanford.menuFont)
                    .foregroundStyle(Stanford.black)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if entry.isPinned {
                    Image(systemName: "pin.fill")
                        .font(Stanford.ui(10))
                        .foregroundStyle(Stanford.textTertiary)
                }
                Spacer(minLength: 8)
                if entry.hasNewResult { NewResultDot() }
                Text(Formatters.relativeShort(entry.lastActivity))
                    .font(Stanford.menuDetailFont)
                    .monospacedDigit()
                    .foregroundStyle(Stanford.textSecondary)
                    .fixedSize()
            }
            .menuRow(isSelected: isSelected, isHovered: isHovered)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("\(entry.title)\n\(entry.state.detail) · \(Formatters.fullDate(entry.lastActivity))")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(entry.title)
        .accessibilityValue(accessibilityValue)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, open)
    }

    private var accessibilityValue: String {
        [
            entry.state.detail,
            entry.hasNewResult ? "New result" : nil,
            entry.isPinned ? "Pinned" : nil,
            Formatters.fullDate(entry.lastActivity)
        ]
        .compactMap { $0 }
        .joined(separator: ", ")
    }
}
