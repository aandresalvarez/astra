import AppKit
import SwiftUI

/// A name that gives way to the buttons beside it. Asked for its ideal size it
/// answers with at most `minimumWidth`, so a long name does not make the row
/// give up its buttons; offered more, it takes it up to its full length.
struct WorkspaceHeaderNameLayout: Layout {
    let minimumWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let text = subviews.first else { return .zero }
        let full = text.sizeThatFits(.unspecified)
        return CGSize(
            width: Self.width(full: full.width, minimum: minimumWidth, offered: proposal.width),
            height: full.height
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }

    static func width(full: CGFloat, minimum: CGFloat, offered: CGFloat?) -> CGFloat {
        min(full, max(minimum, offered ?? minimum))
    }
}

/// A name in the row that opens a list: the workspace or the task.
struct WorkspaceHeaderCrumb<Label: View>: View {
    let isOpen: Bool
    let help: String
    let accessibilityLabel: String
    /// Otherwise it shows with the pointer on the name, or while the list is open.
    var alwaysShowsChevron = false
    /// Runs when the mouse goes down on the name, with the time of that event.
    let onPress: (TimeInterval) -> Void
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                label()
                Image(systemName: "chevron.down")
                    .font(Stanford.ui(10, weight: .bold))
                    .foregroundStyle(Stanford.workspaceAccent)
                    .opacity(alwaysShowsChevron || isHovered || isOpen ? 1 : 0)
            }
            .modifier(WorkspaceHeaderCrumbBox(isOpen: isOpen, isHovered: isHovered))
        }
        .buttonStyle(WorkspaceHeaderCrumbStyle(onPress: onPress))
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(help)
    }
}

/// The name of the workspace above its pages, which opens what the person can
/// do with the workspace.
struct WorkspaceHeaderNameMenu<Name: View, Items: View>: View {
    let workspaceName: String
    @ViewBuilder let items: () -> Items
    @ViewBuilder let name: () -> Name
    @State private var isOpen = false
    @State private var isHovered = false

    var body: some View {
        AppMenu(name: "Workspace options", isPresented: $isOpen, content: items) {
            HStack(spacing: 8) {
                name()
                Image(systemName: "chevron.down")
                    .font(Stanford.ui(11, weight: .bold))
                    .foregroundStyle(Stanford.workspaceAccent)
            }
            .modifier(WorkspaceHeaderCrumbBox(isOpen: isOpen, isHovered: isHovered))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("\(workspaceName)\nWorkspace options")
        .accessibilityLabel(workspaceName)
        .accessibilityHint("Workspace options")
        .accessibilityAddTraits(.isHeader)
    }
}

/// What a name that opens something shows under the pointer.
private struct WorkspaceHeaderCrumbBox: ViewModifier {
    let isOpen: Bool
    let isHovered: Bool

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, WorkspaceHeaderLayout.nameInset)
            .frame(height: 36)
            .background(
                Color.primary.opacity(isOpen ? Stanford.fillPressed : isHovered ? Stanford.fillSoft : 0),
                in: RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
            )
            .contentShape(Rectangle())
    }
}

enum WorkspaceHeaderLayout {
    /// From the edge of a name's box to its letters.
    static let nameInset: CGFloat = 7
    /// Between the name and the tabs. Nothing else sets them apart.
    static let nameToTabs: CGFloat = 22
    static let buttonHeight: CGFloat = 30
    static let moreMenuWidth: CGFloat = 28
    @MainActor static var titleFont: Font { Stanford.ui(18, weight: .bold) }
}

/// How many there are in a page, beside its name.
struct WorkspaceHeaderCount: View {
    let count: Int

    var body: some View {
        Text("\(count)")
            .font(Stanford.ui(12, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .frame(minWidth: 18, minHeight: 18)
            .background(Stanford.workspaceFrameCount, in: Capsule())
    }
}

/// A name in the row that goes back to the page above this one.
struct WorkspaceHeaderLinkCrumb: View {
    let title: String
    let help: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(Stanford.ui(14, weight: .medium))
                .foregroundStyle(Stanford.workspaceFrameSecondaryText)
                .padding(.horizontal, WorkspaceHeaderLayout.nameInset)
                .frame(height: 36)
                .background(
                    Color.primary.opacity(isHovered ? Stanford.fillSoft : 0),
                    in: RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { isHovered = $0 }
        .help(help)
    }
}

private struct WorkspaceHeaderCrumbStyle: ButtonStyle {
    let onPress: (TimeInterval) -> Void

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.7 : 1)
            .onChange(of: configuration.isPressed) {
                guard configuration.isPressed else { return }
                let event = NSApp.currentEvent
                onPress(event?.type == .leftMouseDown ? event?.timestamp ?? 0 : ProcessInfo.processInfo.systemUptime)
            }
    }
}

/// Tells a click that opens a list from one that has just closed it. AppKit
/// closes a popover when the mouse goes down outside it, also on the name it
/// hangs from; the same click ends there and would open it again.
struct WorkspaceHeaderPanelClicks {
    private var pressedAt: TimeInterval = 0
    private var closed: (panel: WorkspaceHeaderPanel, at: TimeInterval)?

    mutating func pressed(at time: TimeInterval) { pressedAt = time }

    /// The list closed by itself, and not by a click that ended on its name.
    mutating func closedByItself(_ panel: WorkspaceHeaderPanel, at time: TimeInterval) { closed = (panel, time) }

    /// Whether the click that ends now also closed this list. It answers once.
    mutating func hasClosed(_ panel: WorkspaceHeaderPanel) -> Bool {
        defer { closed = nil }
        guard let closed, closed.panel == panel else { return false }
        return closed.at >= pressedAt
    }
}

/// A button of the row. Without its words it keeps its icon, its tooltip and
/// its name for VoiceOver.
struct WorkspaceHeaderButton: View {
    enum Style {
        /// The one button with a fill: New task.
        case primary
        /// Only words; the pointer gives it a fill.
        case plain
        /// The same with an icon; filled while the panel it opens is shown.
        case quiet(isOn: Bool)
    }

    let title: String
    let systemImage: String
    let style: Style
    let showsTitle: Bool
    /// A plain button is words only while there is room for them.
    var showsIconWithTitle = true
    let help: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if showsIconWithTitle || !showsTitle {
                    Image(systemName: systemImage)
                        .font(Stanford.ui(showsTitle ? 13 : 14, weight: .medium))
                }
                if showsTitle {
                    Text(title).font(Stanford.ui(13, weight: .semibold))
                }
            }
            .foregroundStyle(Stanford.black)
            .padding(.horizontal, showsTitle ? 11 : 8)
            .frame(height: WorkspaceHeaderLayout.buttonHeight)
            .background(fill, in: shape)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
    }

    private var isOn: Bool {
        if case .quiet(let isOn) = style { return isOn }
        return false
    }

    private var fill: Color {
        switch style {
        case .primary, .quiet(isOn: true):
            Color.primary.opacity(isHovered ? Stanford.strokeActive : Stanford.fillTintPressed)
        case .plain, .quiet:
            Color.primary.opacity(isHovered ? Stanford.fillTint : 0)
        }
    }
}

/// The "…" beside the name of the open task, with what the person does to the
/// task as a whole.
struct WorkspaceHeaderMoreMenu<Items: View>: View {
    @ViewBuilder let items: () -> Items
    @State private var isOpen = false
    @State private var isHovered = false

    var body: some View {
        AppMenu(name: "More actions", isPresented: $isOpen, content: items) {
            Image(systemName: "ellipsis")
                .font(Stanford.ui(14, weight: .semibold))
                .foregroundStyle(Stanford.black)
                .frame(width: WorkspaceHeaderLayout.moreMenuWidth, height: WorkspaceHeaderLayout.buttonHeight)
                .background(
                    Color.primary.opacity(isOpen ? Stanford.fillPressed : isHovered ? Stanford.fillTint : 0),
                    in: RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("More actions")
        .accessibilityLabel("More actions")
    }
}

/// Opens the details of the open task.
struct WorkspaceHeaderDetailsButton: View {
    let isShown: Bool
    let toggle: () -> Void

    var body: some View {
        WorkspaceHeaderButton(
            title: "Details",
            systemImage: "checklist.unchecked",
            style: .quiet(isOn: isShown),
            showsTitle: false,
            help: isShown ? "Hide the task details" : "Show the task details",
            action: toggle
        )
    }
}

/// The state of the open task: an icon, and its words while there is room.
struct WorkspaceHeaderStateLabel: View {
    let state: WorkspaceHeaderTaskState
    let showsTitle: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: state.symbolName)
                .symbolVariant(.fill)
                .font(Stanford.ui(16, weight: .medium))
                .foregroundStyle(state.color)
            if showsTitle {
                Text(state.title)
                    .foregroundStyle(Stanford.black)
            }
        }
        .font(Stanford.ui(13, weight: .medium))
        .fixedSize()
        .help(state.detail)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Task state: \(state.detail)")
    }
}

/// Where the lists of the row hang from: the frame of the name that opens each.
enum WorkspaceHeaderPanel: Hashable {
    case sections
    case tasks

    struct Anchors: PreferenceKey {
        static let defaultValue: [WorkspaceHeaderPanel: Anchor<CGRect>] = [:]

        static func reduce(
            value: inout [WorkspaceHeaderPanel: Anchor<CGRect>],
            nextValue: () -> [WorkspaceHeaderPanel: Anchor<CGRect>]
        ) {
            value.merge(nextValue()) { _, new in new }
        }
    }
}

/// Where the menu of the open task stands. Every step of the row keeps the same
/// room for it, and the menu itself is over the row.
struct WorkspaceHeaderMoreMenuPlace: View {
    var body: some View {
        Color.clear
            .frame(width: WorkspaceHeaderLayout.moreMenuWidth, height: WorkspaceHeaderLayout.buttonHeight)
            .anchorPreference(key: Key.self, value: .bounds) { $0 }
            .accessibilityHidden(true)
    }

    struct Key: PreferenceKey {
        static var defaultValue: Anchor<CGRect>? { nil }
        static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
    }
}

extension View {
    func opensWorkspaceHeaderPanel(_ panel: WorkspaceHeaderPanel) -> some View {
        anchorPreference(key: WorkspaceHeaderPanel.Anchors.self, value: .bounds) { [panel: $0] }
    }
}
