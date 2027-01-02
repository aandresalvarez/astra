import SwiftUI

/// A menu in the look of the app. It takes what a `Menu` takes: buttons,
/// toggles, dividers and the parts in `AppMenuParts`.
///
/// Like a `Menu`, its button has the `buttonStyle` of the caller.
struct AppMenu<Content: View, Label: View>: View {
    /// What a screen reader calls the list.
    var name: String?
    /// A list of choices starts at the one in use. A list of actions starts at none.
    var startsAtCurrent = false
    /// For a button that is there only while the pointer is over its row.
    var isPresented: Binding<Bool>?
    /// The side of the button the menu hangs on.
    var edge: Edge = .bottom
    @ViewBuilder let content: () -> Content
    @ViewBuilder let label: () -> Label

    @State private var isOpen = false

    var body: some View {
        let isOpen = isPresented ?? $isOpen
        Button {
            if isOpen.wrappedValue { isOpen.wrappedValue = false } else { AppMenuModel.open(isOpen) }
        } label: { label().contentShape(Rectangle()) }
            .popover(isPresented: isOpen, arrowEdge: edge) {
                AppMenuList(name: name, startsAtCurrent: startsAtCurrent, content: content) {
                    isOpen.wrappedValue = false
                }
                .menuSurface()
            }
    }
}

extension View {
    /// The same menu, for the right button of the mouse. Nothing opens while
    /// `isOn` is false: a menu without items is not a menu.
    func appContextMenu<Items: View>(isOn: Bool = true, @ViewBuilder _ items: @escaping () -> Items) -> some View {
        modifier(AppContextMenu(isOn: isOn, items: items))
    }

    /// For what lies over other content: a right click on it must not reach the
    /// menus below.
    func coversAppContextMenus() -> some View {
        background { AppMenuPlace(onOpen: nil).allowsHitTesting(false).accessibilityHidden(true) }
    }
}

private struct AppContextMenu<Items: View>: ViewModifier {
    let isOn: Bool
    let items: () -> Items

    @State private var isOpen = false
    @State private var place = CGPoint.zero

    func body(content: Content) -> some View {
        content
            .background {
                if isOn {
                    AppMenuPlace { point in
                        place = point
                        AppMenuModel.open($isOpen)
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .popover(
                isPresented: $isOpen,
                attachmentAnchor: .rect(.rect(CGRect(origin: place, size: CGSize(width: 1, height: 1)))),
                arrowEdge: .bottom
            ) {
                AppMenuList(name: nil, startsAtCurrent: false, content: items) { isOpen = false }
                    .menuSurface()
            }
            .accessibilityAction(.showMenu) { if isOn { AppMenuModel.open($isOpen) } }
    }
}

/// What the rows of an open menu share.
@MainActor
@Observable
final class AppMenuModel {
    /// One row, as the keyboard sees it.
    struct Row: Equatable {
        let id: UUID
        var isOff = false
        var isCurrent = false
    }

    enum Key { case press, open, close }

    /// What a key asked of a row. The number makes two equal ones differ.
    struct Order: Equatable {
        let row: UUID
        let key: Key
        let number: Int
    }

    var rows: [Row] = []
    private(set) var selection: UUID?
    /// An arrow key set `selection`, and not the pointer.
    private(set) var isMovingByKey = false
    /// One group is open at a time, so the list stays short.
    var openGroup: UUID?
    private(set) var order: Order?
    @ObservationIgnored private let close: () -> Void

    @ObservationIgnored private static weak var shown: AppMenuModel?

    init(close: @escaping () -> Void = {}) { self.close = close }

    /// Opens one menu at a time. The one that is open closes first, and not in
    /// the same update: SwiftUI keeps a popover that another one takes the place
    /// of, and shows it again when the window changes.
    static func open(_ isOpen: Binding<Bool>) {
        guard let shown else { return isOpen.wrappedValue = true }
        shown.dismiss()
        DispatchQueue.main.async { isOpen.wrappedValue = true }
    }

    func appeared() { Self.shown = self }

    func disappeared() { if Self.shown === self { Self.shown = nil } }

    /// The menu is closed when the action runs, as with a menu of the system:
    /// what it opens next has the window for itself.
    func perform(_ action: @escaping () -> Void) {
        close()
        DispatchQueue.main.async(execute: action)
    }

    func dismiss() { close() }

    func move(by offset: Int) {
        isMovingByKey = true
        selection = Self.moved(from: selection, by: offset, in: rows)
    }

    /// Where the keys start. A long list shows it.
    func start(at row: UUID?) {
        isMovingByKey = true
        selection = row
    }

    func point(at row: UUID?) {
        isMovingByKey = false
        selection = row
    }

    func send(_ key: Key) {
        if let selection { send(key, to: selection) }
    }

    func send(_ key: Key, to row: UUID) {
        guard rows.contains(where: { $0.id == row && !$0.isOff }) else { return }
        order = Order(row: row, key: key, number: (order?.number ?? 0) + 1)
    }

    /// The row an arrow key moves to. It passes over rows that are off and
    /// stops at both ends.
    static func moved(from id: UUID?, by offset: Int, in rows: [Row]) -> UUID? {
        let open = rows.filter { !$0.isOff }
        guard !open.isEmpty else { return nil }
        guard let index = open.firstIndex(where: { $0.id == id }) else {
            return offset < 0 ? open[open.count - 1].id : open[0].id
        }
        return open[min(max(index + offset, 0), open.count - 1)].id
    }
}

private struct AppMenuModelKey: EnvironmentKey {
    static var defaultValue: AppMenuModel? { nil }
}

extension EnvironmentValues {
    /// The menu around this view. Nil in a menu of macOS, as in Settings.
    var appMenu: AppMenuModel? {
        get { self[AppMenuModelKey.self] }
        set { self[AppMenuModelKey.self] = newValue }
    }
}

/// The rows of the open menu, from top to bottom.
struct AppMenuRowsKey: PreferenceKey {
    static let defaultValue: [AppMenuModel.Row] = []
    static func reduce(value: inout [AppMenuModel.Row], nextValue: () -> [AppMenuModel.Row]) { value += nextValue() }
}

struct AppMenuList<Content: View>: View {
    let name: String?
    let startsAtCurrent: Bool
    let content: () -> Content

    @State private var model: AppMenuModel
    @FocusState private var isFocused: Bool

    init(
        name: String?, startsAtCurrent: Bool, @ViewBuilder content: @escaping () -> Content, onClose: @escaping () -> Void
    ) {
        self.name = name
        self.startsAtCurrent = startsAtCurrent
        self.content = content
        _model = State(wrappedValue: AppMenuModel(close: onClose))
    }

    var body: some View {
        ScrollViewReader { reader in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0, content: content)
                    .padding(MenuLayout.padding)
            }
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of: model.selection) { _, row in
                // Under the pointer a row is in view already.
                if let row, model.isMovingByKey { reader.scrollTo(row) }
            }
        }
        .frame(minWidth: MenuLayout.minWidth, maxWidth: MenuLayout.maxWidth, maxHeight: MenuLayout.maxHeight)
        .fixedSize()
        .modifier(AppMenuLook())
        .environment(\.appMenu, model)
        .onPreferenceChange(AppMenuRowsKey.self) { rows in
            if startsAtCurrent, model.rows.isEmpty { model.start(at: rows.first { $0.isCurrent && !$0.isOff }?.id) }
            model.rows = rows
        }
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .onKeyPress(keys: [.downArrow, .upArrow, .leftArrow, .rightArrow, .return, .space, .escape], action: press)
        .onAppear(perform: model.appeared)
        .onDisappear(perform: model.disappeared)
        .task {
            // A request made before the popover's window is ready is dropped.
            try? await Task.sleep(for: .milliseconds(60))
            isFocused = true
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(name ?? "Menu")
    }

    private func press(_ press: KeyPress) -> KeyPress.Result {
        switch press.key {
        case .downArrow: model.move(by: 1)
        case .upArrow: model.move(by: -1)
        case .rightArrow: model.send(.open)
        case .leftArrow: model.send(.close)
        case .escape: model.dismiss()
        // With no row chosen, Return is for the row that has it as its shortcut.
        case .return where model.selection == nil: return .ignored
        default: model.send(.press)
        }
        return .handled
    }
}

/// What the caller set for its own button must not reach the rows.
private struct AppMenuLook: ViewModifier {
    func body(content: Content) -> some View {
        content
            .buttonStyle(AppMenuButtonStyle())
            .toggleStyle(AppMenuToggleStyle())
            .labelStyle(AppMenuLabelStyle())
            .controlSize(.regular)
            .font(Stanford.menuFont)
            .foregroundStyle(Stanford.black, Stanford.textSecondary)
            .multilineTextAlignment(.leading)
            .lineLimit(1)
            .truncationMode(.middle)
    }
}
