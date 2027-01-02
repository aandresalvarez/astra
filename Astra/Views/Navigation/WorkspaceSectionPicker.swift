import SwiftUI

struct WorkspaceSectionPickerItem: Equatable, Identifiable {
    let section: WorkspaceSection
    let title: String
    let count: Int?
    /// It holds text that is not saved.
    var isEdited = false
    /// Something on it needs the person.
    var isBroken = false
    var id: WorkspaceSection { section }

    /// The page an arrow key moves to. It stops at both ends.
    static func moved(
        from section: WorkspaceSection,
        by offset: Int,
        in items: [WorkspaceSectionPickerItem]
    ) -> WorkspaceSection {
        guard let last = items.indices.last else { return section }
        guard let index = items.firstIndex(where: { $0.section == section }) else { return items[0].section }
        return items[min(max(index + offset, 0), last)].section
    }
}

/// The list under the workspace name: the pages of the workspace, in the order
/// the tabs have.
struct WorkspaceSectionPicker: View {
    let items: [WorkspaceSectionPickerItem]
    let onOpen: (WorkspaceSection) -> Void
    let onClose: () -> Void
    @State private var selection: WorkspaceSection
    @FocusState private var isFocused: Bool

    init(
        items: [WorkspaceSectionPickerItem],
        selection: WorkspaceSection,
        onOpen: @escaping (WorkspaceSection) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.items = items
        self.onOpen = onOpen
        self.onClose = onClose
        _selection = State(initialValue: selection)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(items) { item in row(item) }
        }
        .padding(MenuLayout.padding)
        .frame(width: 240)
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .onKeyPress(.downArrow) { move(by: 1) }
        .onKeyPress(.upArrow) { move(by: -1) }
        .onKeyPress(.return) {
            onOpen(selection)
            return .handled
        }
        .onKeyPress(.escape) {
            onClose()
            return .handled
        }
        .onAppear { isFocused = true }
        .task {
            // There is no text field to take the keyboard, and a request made
            // before the popover's window is ready is dropped.
            try? await Task.sleep(for: .milliseconds(60))
            isFocused = true
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Pages of this workspace")
    }

    private func move(by offset: Int) -> KeyPress.Result {
        selection = WorkspaceSectionPickerItem.moved(from: selection, by: offset, in: items)
        return .handled
    }

    private func row(_ item: WorkspaceSectionPickerItem) -> some View {
        let isSelected = item.section == selection
        return Button { onOpen(item.section) } label: {
            HStack(spacing: MenuLayout.iconSpacing) {
                Image(systemName: item.section.symbolName)
                    .font(Stanford.menuIconFont)
                    .foregroundStyle(Stanford.textSecondary)
                    .frame(width: MenuLayout.iconWidth)
                Text(item.title)
                    .font(Stanford.menuFont)
                    .foregroundStyle(Stanford.black)
                Spacer(minLength: 8)
                if item.isEdited { WorkspaceSectionEditedMark(showsWord: true) }
                if let count = item.count {
                    Text("\(count)")
                        .font(Stanford.menuDetailFont)
                        .monospacedDigit()
                        .foregroundStyle(Stanford.textSecondary)
                }
                if item.isBroken { CapabilityRepairMarkView() }
            }
            .menuRow(isSelected: isSelected)
        }
        .buttonStyle(.plain)
        .onHover { if $0 { selection = item.section } }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Says that a page holds text the person has not saved: the word, or a dot
/// where there is no room for it.
struct WorkspaceSectionEditedMark: View {
    static let title = "Edited"
    let showsWord: Bool

    var body: some View {
        if showsWord {
            Text(Self.title)
                .font(Stanford.ui(12))
                .foregroundStyle(Stanford.textSecondary)
        } else {
            Circle()
                .fill(Stanford.textSecondary)
                .frame(width: 5, height: 5)
                .accessibilityLabel(Self.title)
        }
    }
}
