import SwiftUI

/// Measures of a list that drops down from a button. Every one of them takes
/// them from here, so they look like one family.
enum MenuLayout {
    /// Between the edge of the menu and its rows.
    static let padding: CGFloat = 6
    static let rowInset: CGFloat = 10
    static let rowHeight: CGFloat = 34
    /// A row with a second line of text.
    static let detailRowHeight: CGFloat = 48
    static let iconWidth: CGFloat = 20
    static let iconSpacing: CGFloat = 10
    static let searchHeight: CGFloat = 40
    /// A line that only says something.
    static let factHeight: CGFloat = 26
    /// How far the rows of a group without an icon stand in.
    static let groupInset: CGFloat = 14
    /// A menu is as wide as its longest row, between these two.
    static let minWidth: CGFloat = 200
    static let maxWidth: CGFloat = 340
    static let noteWidth: CGFloat = 240
    /// A longer one scrolls.
    static let maxHeight: CGFloat = 560
    /// More than the arrow of a popover is long.
    static let arrowReach: CGFloat = 24
    /// From the edge of the menu to what stands outside the rows.
    static var contentInset: CGFloat { padding + rowInset }
}

extension Stanford {
    static var menuFont: Font { ui(13) }
    static var menuIconFont: Font { ui(13) }
    static var menuHeaderFont: Font { ui(11, weight: .semibold) }
    static var menuDetailFont: Font { ui(11) }
}

extension View {
    /// The surface of a popover: one opaque color, its arrow included, in the
    /// scheme of the content. Without it the system shows what is behind the
    /// window through the menu.
    func menuSurface() -> some View {
        tint(Stanford.workspaceAccent)
            // The arrow is outside the content. The popover cuts the color to
            // its own shape.
            .background { Stanford.menuBackground.padding(-MenuLayout.arrowReach) }
            .workspaceContentScheme()
    }

    /// The box of a row: what Return opens is darker than what is under the
    /// pointer, and both have the same shape in every menu.
    func menuRow(isSelected: Bool = false, isHovered: Bool = false, height: CGFloat = MenuLayout.rowHeight) -> some View {
        padding(.horizontal, MenuLayout.rowInset)
            .frame(maxWidth: .infinity, minHeight: height, alignment: .leading)
            .background(
                isSelected ? Stanford.selectionFill : (isHovered ? Stanford.hoverFill : .clear),
                in: RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
            )
            .contentShape(Rectangle())
    }
}

/// The name over a group of rows.
struct MenuHeader: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .font(Stanford.menuHeaderFont)
            .foregroundStyle(Stanford.textSecondary)
            .padding(.horizontal, MenuLayout.rowInset)
            .padding(.top, 8)
            .padding(.bottom, 4)
            .accessibilityAddTraits(.isHeader)
    }
}

/// The mark of the row that is in use.
struct MenuCheckmark: View {
    var body: some View {
        Image(systemName: "checkmark")
            .font(Stanford.ui(12, weight: .semibold))
            .foregroundStyle(Stanford.workspaceAccent)
    }
}

/// A row of a menu that has more than a name in it.
struct MenuRowButtonStyle: ButtonStyle {
    var isCurrent = false

    func makeBody(configuration: Configuration) -> some View {
        MenuRowButton(isCurrent: isCurrent, label: configuration.label)
    }
}

private struct MenuRowButton<Label: View>: View {
    let isCurrent: Bool
    let label: Label

    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    var body: some View {
        label
            // A row with a path under its name is as high as it needs.
            .padding(.vertical, 4)
            .menuRow(isSelected: isCurrent, isHovered: isHovered && isEnabled)
            .padding(.horizontal, MenuLayout.padding)
            .onHover { isHovered = $0 }
    }
}

extension View {
    /// For a `Menu` with a `MenuFieldLabel`: a field with a fine edge in place
    /// of the system's button, which has its own letter and a filled arrow.
    func menuFieldStyle() -> some View {
        menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
    }

    /// The search field at the top of a menu: as wide as the menu, with a line
    /// under it.
    func menuSearchField() -> some View {
        VStack(spacing: 0) {
            padding(.horizontal, MenuLayout.contentInset)
                .frame(height: MenuLayout.searchHeight)
            Divider()
        }
    }
}

struct MenuFieldLabel: View {
    let title: String
    let size: CGFloat
    /// Two arrows for a value to choose, one for a list of actions.
    let symbolName: String

    init(_ title: String, size: CGFloat = 12, symbolName: String = "chevron.up.chevron.down") {
        self.title = title
        self.size = size
        self.symbolName = symbolName
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(title).font(Stanford.ui(size)).foregroundStyle(Stanford.black).lineLimit(1)
            Spacer(minLength: 4)
            Image(systemName: symbolName)
                .font(Stanford.ui(9, weight: .semibold))
                .foregroundStyle(Stanford.textSecondary)
        }
        .padding(.horizontal, MenuLayout.rowInset)
        .frame(maxWidth: .infinity, minHeight: 30)
        .overlay {
            RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
                .strokeBorder(Stanford.workspaceBorder, lineWidth: 1)
        }
        .contentShape(Rectangle())
    }
}
