import SwiftUI

/// A capability or a connection in a workspace: a switch, and what this
/// workspace changes for itself behind the arrow. It keeps no state, so the
/// switch shows what is saved and goes back by itself when a change fails.
struct CapabilitySwitchRow<Values: View, Details: View>: View {
    private static var logoSize: CGFloat { 28 }

    private let title: String
    private let detail: String
    private let wrapsDetail: Bool
    private let mark: CapabilityMark?
    private let isFirst: Bool
    private let isOn: Bool?
    private let isEnabled: Bool
    private let switchHelp: String
    private let isOpen: Bool
    private let onSwitch: (Bool) -> Void
    private let onToggleOpen: (() -> Void)?
    private let values: Values
    private let details: Details
    /// The switch then says what is on, and cannot change it.
    @Environment(\.isWorkspaceArchived) private var isArchived

    /// - Parameters:
    ///   - wrapsDetail: for a sentence that has to be read to its end. The row grows with it.
    ///   - mark: nil for a connection under its capability: the row is indented.
    ///   - isOn: nil draws no switch.
    ///   - onToggleOpen: nil draws no arrow, and the row is then not a button.
    ///   - values: before the switch, such as a project or a badge.
    ///   - details: under the row while it is open.
    init(
        title: String, detail: String = "", wrapsDetail: Bool = false, mark: CapabilityMark? = nil, isFirst: Bool = false,
        isOn: Bool?, isEnabled: Bool = true, switchHelp: String = "", isOpen: Bool = false,
        onSwitch: @escaping (Bool) -> Void = { _ in }, onToggleOpen: (() -> Void)? = nil,
        @ViewBuilder values: () -> Values, @ViewBuilder details: () -> Details
    ) {
        self.title = title
        self.detail = detail
        self.wrapsDetail = wrapsDetail
        self.mark = mark
        self.isFirst = isFirst
        self.isOn = isOn
        self.isEnabled = isEnabled
        self.switchHelp = switchHelp
        self.isOpen = isOpen
        self.onSwitch = onSwitch
        self.onToggleOpen = onToggleOpen
        self.values = values()
        self.details = details()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !isFirst { Divider().padding(.leading, Self.logoSize + 12) }
            HStack(spacing: 12) {
                if let onToggleOpen {
                    Button(action: onToggleOpen) { text.contentShape(Rectangle()) }
                        .buttonStyle(.plain)
                        .accessibilityHint(isOpen ? "Hides the settings" : "Shows the settings")
                } else {
                    text.accessibilityElement(children: .combine)
                }
                values
                if let isOn {
                    Toggle(isOn: Binding(get: { isOn }, set: { onSwitch($0) })) { Text(title) }
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .tint(Stanford.workspaceAccent)
                        .disabled(!isEnabled || isArchived)
                        .help(isArchived ? "" : switchHelp)
                }
                if let onToggleOpen {
                    Button(action: onToggleOpen) {
                        Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Stanford.textSecondary)
                            .frame(width: 20, height: 30)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(isOpen ? "Hide the settings" : "Show the settings")
                    .accessibilityLabel(isOpen ? "Close \(title)" : "Open \(title)")
                }
            }
            .padding(.vertical, wrapsDetail ? 8 : 0)
            .frame(minHeight: height, maxHeight: wrapsDetail ? nil : height)
            if isOpen {
                VStack(alignment: .leading, spacing: 10) { details }
                    .padding(.leading, Self.logoSize + 12)
                    .padding(.top, 2)
                    .padding(.bottom, 16)
            }
        }
    }

    private var height: CGFloat { mark == nil ? 50 : 56 }

    private var text: some View {
        HStack(spacing: 12) {
            if let mark {
                CapabilityLogoTile(mark, size: Self.logoSize)
            } else {
                Color.clear.frame(width: Self.logoSize, height: Self.logoSize)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(Stanford.ui(15, weight: mark == nil ? .regular : .semibold))
                    .foregroundStyle(Stanford.black)
                if !detail.isEmpty {
                    Text(detail)
                        .font(Stanford.ui(13))
                        .foregroundStyle(Stanford.textSecondary)
                        .lineLimit(wrapsDetail ? nil : 1)
                        .fixedSize(horizontal: false, vertical: wrapsDetail)
                }
            }
            .lineLimit(1)
            Spacer(minLength: 12)
        }
    }
}
