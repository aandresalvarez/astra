import SwiftUI

// What stands in an `AppMenu` besides buttons and toggles.

/// The line between two groups of rows.
struct MenuDivider: View {
    var body: some View {
        // A `Divider` takes the color of the letters here.
        Rectangle()
            .fill(Stanford.separator)
            .frame(height: 1)
            .padding(.vertical, MenuLayout.padding)
            .padding(.horizontal, MenuLayout.rowInset)
            .accessibilityHidden(true)
    }
}

/// Rows that belong together, with a name over them or a line.
struct MenuSection<Content: View>: View {
    private let title: String?
    private let divides: Bool
    private let content: () -> Content

    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        divides = false
        self.content = content
    }

    init(divides: Bool, @ViewBuilder content: @escaping () -> Content) {
        title = nil
        self.divides = divides
        self.content = content
    }

    var body: some View {
        if divides { MenuDivider() }
        if let title { MenuHeader(title) }
        content()
    }
}

/// A value to choose, with a mark on the one in use.
struct MenuChoice: View {
    let title: String
    var detail: String?
    var systemImage: String?
    let isCurrent: Bool
    let action: () -> Void

    init(
        _ title: String, detail: String? = nil, systemImage: String? = nil, isCurrent: Bool,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.detail = detail
        self.systemImage = systemImage
        self.isCurrent = isCurrent
        self.action = action
    }

    var body: some View {
        AppMenuRow(isCurrent: isCurrent, hasDetail: detail != nil, action: action) {
            if let systemImage {
                Label { words } icon: { Image(systemName: systemImage) }
            } else {
                words
            }
        }
    }

    @ViewBuilder
    private var words: some View {
        if let detail {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(detail)
                    .font(Stanford.menuDetailFont)
                    .foregroundStyle(Stanford.textSecondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            Text(title)
        }
    }
}

/// The values of one setting, in place of a `Picker`.
struct MenuChoices<Value: Hashable>: View {
    let title: String
    /// Over the rows. A menu that is only for this setting needs no name there.
    var showsTitle = true
    @Binding var selection: Value
    let values: [Value]
    var systemImage: ((Value) -> String)?
    let name: (Value) -> String

    var body: some View {
        if showsTitle { MenuHeader(title) }
        ForEach(values, id: \.self) { value in
            MenuChoice(name(value), systemImage: systemImage?(value), isCurrent: value == selection) {
                selection = value
            }
        }
    }
}

/// A menu in a menu. It opens in its place, so nothing covers what is beside it.
struct MenuGroup<Content: View>: View {
    let title: String
    let systemImage: String?
    @ViewBuilder let content: () -> Content
    @Environment(\.appMenu) private var menu
    @State private var id = UUID()

    init(_ title: String, systemImage: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.systemImage = systemImage
        self.content = content
    }

    var body: some View {
        if let menu {
            let isOpen = menu.openGroup == id
            AppMenuRow(id: id, isOpen: isOpen, action: { menu.openGroup = isOpen ? nil : id }) { name }
            if isOpen {
                VStack(alignment: .leading, spacing: 0, content: content)
                    .padding(.leading, systemImage == nil ? MenuLayout.groupInset : MenuLayout.iconWidth + MenuLayout.iconSpacing)
            }
        }
    }

    @ViewBuilder
    private var name: some View {
        if let systemImage { Label(title, systemImage: systemImage) } else { Text(title) }
    }
}

/// A line to read. It does nothing.
struct MenuFact: View {
    let text: String
    let systemImage: String
    /// For an icon that says a state.
    let iconColor: Color?

    init(_ text: String, systemImage: String, iconColor: Color? = nil) {
        self.text = text
        self.systemImage = systemImage
        self.iconColor = iconColor
    }

    var body: some View {
        label
            .foregroundStyle(Stanford.textSecondary)
            .padding(.horizontal, MenuLayout.rowInset)
            .frame(minHeight: MenuLayout.factHeight)
            .accessibilityElement(children: .combine)
    }

    private var label: some View {
        Label {
            Text(text)
        } icon: {
            if let iconColor {
                Image(systemName: systemImage).foregroundStyle(iconColor)
            } else {
                Image(systemName: systemImage)
            }
        }
    }
}

/// Words that explain the rows above them.
struct MenuNote: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(Stanford.menuDetailFont)
            .foregroundStyle(Stanford.textSecondary)
            .lineLimit(nil)
            .frame(maxWidth: MenuLayout.noteWidth, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, MenuLayout.rowInset)
            .padding(.vertical, 4)
    }
}

/// A setting in a form: the value in use in a field, and a menu with the others.
struct MenuField<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let values: [Value]
    let name: (Value) -> String

    init(_ title: String, selection: Binding<Value>, values: [Value], name: @escaping (Value) -> String) {
        self.title = title
        _selection = selection
        self.values = values
        self.name = name
    }

    var body: some View {
        AppMenu(name: title, startsAtCurrent: true) {
            MenuChoices(title: title, showsTitle: false, selection: $selection, values: values, name: name)
        } label: {
            MenuFieldLabel(name(selection), size: 13)
        }
        .menuFieldStyle()
        .accessibilityLabel(title)
        .accessibilityValue(name(selection))
    }
}

/// The same with its name before it, as a `Picker` in a form has.
struct LabeledMenuField<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let values: [Value]
    let name: (Value) -> String

    init(_ title: String, selection: Binding<Value>, values: [Value], name: @escaping (Value) -> String) {
        self.title = title
        _selection = selection
        self.values = values
        self.name = name
    }

    var body: some View {
        LabeledContent(title) {
            MenuField(title, selection: $selection, values: values, name: name)
        }
    }
}

// MARK: - Shortcuts

extension View {
    /// A key for a row of a menu. `keyboardShortcut` would run the action and
    /// leave the app's menu open.
    func menuShortcut(_ key: KeyEquivalent, modifiers: EventModifiers = .command) -> some View {
        modifier(MenuShortcut(shortcut: KeyboardShortcut(key, modifiers: modifiers)))
    }
}

private struct MenuShortcut: ViewModifier {
    let shortcut: KeyboardShortcut
    @Environment(\.appMenu) private var menu
    @State private var row = UUID()

    func body(content: Content) -> some View {
        content
            .environment(\.menuShortcut, MenuRowShortcut(row: row, shortcut: shortcut))
            .background {
                if let menu {
                    Button("") { menu.send(.press, to: row) }
                        .buttonStyle(.plain)
                        .keyboardShortcut(shortcut)
                        .opacity(0)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

private struct MenuRowShortcut {
    let row: UUID
    let shortcut: KeyboardShortcut
}

private struct MenuShortcutKey: EnvironmentKey {
    static let defaultValue: MenuRowShortcut? = nil
}

private extension EnvironmentValues {
    var menuShortcut: MenuRowShortcut? {
        get { self[MenuShortcutKey.self] }
        set { self[MenuShortcutKey.self] = newValue }
    }
}

// MARK: - Rows

/// The box of a row, and what the pointer and the keyboard do with it.
struct AppMenuRow<Words: View>: View {
    private let givenID: UUID?
    private let isCurrent: Bool
    private let isDestructive: Bool
    private let hasDetail: Bool
    /// Nil for a row that is no group.
    private let isOpen: Bool?
    private let action: () -> Void
    private let words: Words

    @Environment(\.appMenu) private var menu
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.menuShortcut) private var shortcut
    @State private var ownID = UUID()

    init(
        id: UUID? = nil, isCurrent: Bool = false, isDestructive: Bool = false, hasDetail: Bool = false,
        isOpen: Bool? = nil, action: @escaping () -> Void, @ViewBuilder words: () -> Words
    ) {
        givenID = id
        self.isCurrent = isCurrent
        self.isDestructive = isDestructive
        self.hasDetail = hasDetail
        self.isOpen = isOpen
        self.action = action
        self.words = words()
    }

    private var id: UUID { givenID ?? shortcut?.row ?? ownID }

    var body: some View {
        Button(action: press) {
            HStack(spacing: 0) {
                words
                Spacer(minLength: MenuLayout.iconSpacing)
                if let shortcut { Text(Self.words(shortcut.shortcut)).foregroundStyle(Stanford.textSecondary) }
                if isCurrent { MenuCheckmark() }
                if let isOpen {
                    Image(systemName: "chevron.right")
                        .font(Stanford.ui(10, weight: .semibold))
                        .foregroundStyle(Stanford.textSecondary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                }
            }
            .foregroundStyle(
                isDestructive ? Stanford.statusError : Stanford.black,
                isDestructive ? Stanford.statusError : Stanford.textSecondary
            )
            .menuRow(
                isSelected: menu?.selection == id,
                height: hasDetail ? MenuLayout.detailRowHeight : MenuLayout.rowHeight
            )
            .opacity(isEnabled ? 1 : 0.45)
        }
        .buttonStyle(.plain)
        .id(id)
        .onHover(perform: point)
        .onChange(of: menu?.order) { _, order in follow(order) }
        .preference(key: AppMenuRowsKey.self, value: [AppMenuModel.Row(id: id, isOff: !isEnabled, isCurrent: isCurrent)])
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .accessibilityValue(isOpen.map { $0 ? "Open" : "Closed" } ?? "")
    }

    private func press() {
        // A group stays in the menu; everything else closes it.
        if isOpen == nil, let menu { menu.perform(action) } else { action() }
    }

    private func point(_ isOver: Bool) {
        guard let menu, isEnabled else { return }
        if isOver {
            menu.point(at: id)
        } else if menu.selection == id {
            menu.point(at: nil)
        }
    }

    private func follow(_ order: AppMenuModel.Order?) {
        guard let order, order.row == id, isEnabled else { return }
        switch order.key {
        case .press: press()
        case .open: if isOpen == false { action() }
        case .close: if isOpen == true { action() }
        }
    }

    /// "⌘1", as a menu of the system writes it.
    private static func words(_ shortcut: KeyboardShortcut) -> String {
        let marks: [(EventModifiers, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        let signs: [KeyEquivalent: String] = [.return: "↩", .delete: "⌫", .escape: "⎋"]
        let key = signs[shortcut.key] ?? String(shortcut.key.character).uppercased()
        return marks.filter { shortcut.modifiers.contains($0.0) }.map(\.1).joined() + key
    }
}

struct AppMenuButtonStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        AppMenuRow(isDestructive: configuration.role == .destructive, action: configuration.trigger) {
            configuration.label
        }
    }
}

struct AppMenuToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        AppMenuRow(isCurrent: configuration.isOn, action: { configuration.$isOn.wrappedValue.toggle() }) {
            configuration.label
        }
    }
}

/// The icons of a menu stand in one column.
struct AppMenuLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: MenuLayout.iconSpacing) {
            configuration.icon
                .font(Stanford.menuIconFont)
                .foregroundStyle(Stanford.textSecondary)
                .frame(width: MenuLayout.iconWidth)
            configuration.title
        }
    }
}
