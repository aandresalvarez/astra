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
                    .foregroundStyle(Stanford.textSecondary)
            }
            .padding(.horizontal, 7)
            .frame(height: 36)
            .background(
                Color.primary.opacity(isOpen ? Stanford.fillPressed : isHovered ? Stanford.fillSoft : 0),
                in: RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceHeaderCrumbStyle(onPress: onPress))
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(help)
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
                .foregroundStyle(Stanford.textSecondary)
                .padding(.horizontal, 7)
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
        /// The one filled button: New task.
        case primary
        case bordered
        /// No border; tinted while the panel it opens is shown.
        case quiet(isOn: Bool)
    }

    let title: String
    let systemImage: String
    let style: Style
    let showsTitle: Bool
    /// A bordered button is words only while there is room for them.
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
            .foregroundStyle(foreground)
            .padding(.horizontal, showsTitle ? 11 : 8)
            .frame(height: 30)
            .background(fill, in: shape)
            .overlay {
                if case .bordered = style { shape.strokeBorder(Color.primary.opacity(Stanford.strokeActive)) }
            }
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

    private var foreground: Color {
        switch style {
        // The accent is light in dark mode, where white on it is hard to read.
        case .primary: Stanford.workspaceTileText
        case .bordered: Stanford.black
        case .quiet(let isOn): isOn ? Stanford.interactive : Stanford.black
        }
    }

    private var fill: Color {
        switch style {
        case .primary:
            Stanford.interactive
        case .quiet(isOn: true):
            Stanford.interactive.opacity(isHovered ? Stanford.fillTintPressed : Stanford.fillTint)
        case .bordered, .quiet:
            Color.primary.opacity(isHovered ? Stanford.fillSoft : 0)
        }
    }
}

/// The state of the open task: an icon, and its words while there is room.
struct WorkspaceHeaderStateLabel: View {
    let state: WorkspaceHeaderTaskState
    let showsTitle: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: state.symbolName).foregroundStyle(state.color)
            if showsTitle {
                Text(state.title)
                    .foregroundStyle(state.needsPerson ? Stanford.black : Stanford.textSecondary)
            }
        }
        .font(Stanford.ui(13))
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

extension View {
    func opensWorkspaceHeaderPanel(_ panel: WorkspaceHeaderPanel) -> some View {
        anchorPreference(key: WorkspaceHeaderPanel.Anchors.self, value: .bounds) { [panel: $0] }
    }
}
