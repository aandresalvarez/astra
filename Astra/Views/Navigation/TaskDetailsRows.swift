import SwiftUI

enum TaskDetailsLayout {
    static let padding: CGFloat = 16
    static let groupSpacing: CGFloat = 14
    static let titleHeight: CGFloat = 26
    static let rowHeight: CGFloat = 28
    static let iconWidth: CGFloat = 18
    static let iconSpacing: CGFloat = 8
    /// Where the text of a row starts, for a line without an icon.
    static let textInset = iconWidth + iconSpacing
}

/// A quiet title and its rows, without a box.
struct TaskDetailsGroup<Accessory: View, Content: View>: View {
    private let title: String
    private let accessory: Accessory
    private let content: Content

    init(title: String, @ViewBuilder accessory: () -> Accessory, @ViewBuilder content: () -> Content) {
        self.title = title
        self.accessory = accessory()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(title)
                    .font(Stanford.ui(13, weight: .semibold))
                    .foregroundStyle(Stanford.textSecondary)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                accessory
            }
            .frame(minHeight: TaskDetailsLayout.titleHeight)
            content
        }
    }
}

extension TaskDetailsGroup where Accessory == EmptyView {
    init(title: String, @ViewBuilder content: () -> Content) {
        self.init(title: title, accessory: { EmptyView() }, content: content)
    }
}

/// One fact on one line. The value gives way before the title.
struct TaskDetailsRow: View {
    enum Accessory {
        case disclosure(isExpanded: Bool)
        case goes
    }

    let symbolName: String
    let title: String
    var titleTruncation = Text.TruncationMode.tail
    var value = ""
    var valueColor = Stanford.textSecondary
    var accessory: Accessory?

    var body: some View {
        HStack(spacing: TaskDetailsLayout.iconSpacing) {
            Image(systemName: symbolName)
                .foregroundStyle(Stanford.textSecondary)
                .frame(width: TaskDetailsLayout.iconWidth)
            Text(title)
                .lineLimit(1)
                .truncationMode(titleTruncation)
                .layoutPriority(1)
            Spacer(minLength: value.isEmpty ? 0 : 8)
            if !value.isEmpty {
                Text(value)
                    .foregroundStyle(valueColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if let accessory {
                Image(systemName: symbolName(of: accessory))
                    .font(Stanford.ui(9, weight: .semibold))
                    .foregroundStyle(Stanford.textTertiary)
                    .frame(width: 10)
            }
        }
        .font(Stanford.ui(13))
        .frame(maxWidth: .infinity, minHeight: TaskDetailsLayout.rowHeight, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func symbolName(of accessory: Accessory) -> String {
        switch accessory {
        case .disclosure(let isExpanded): isExpanded ? "chevron.down" : "chevron.right"
        case .goes: "chevron.right"
        }
    }
}

/// A row that does something says so under the pointer. At rest it looks like
/// the facts around it.
struct TaskDetailsRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Surface(isPressed: configuration.isPressed) { configuration.label }
    }

    private struct Surface<Label: View>: View {
        let isPressed: Bool
        @ViewBuilder let label: () -> Label
        @State private var isHovered = false

        var body: some View {
            label()
                .background {
                    RoundedRectangle(cornerRadius: Stanford.radiusSmall)
                        .fill(Color.primary.opacity(isPressed ? 0.09 : isHovered ? 0.05 : 0))
                        .padding(.horizontal, -6)
                }
                .onHover { isHovered = $0 }
        }
    }
}

/// The one thing to do next in a group.
struct TaskDetailsActionButton: View {
    let title: String
    let symbolName: String
    var isWorking = false
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if isWorking {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: symbolName)
                }
                Text(title).lineLimit(1)
            }
            .font(Stanford.ui(13, weight: .semibold))
            .foregroundStyle(isEnabled || isWorking ? Stanford.workspaceAccent : Stanford.textTertiary)
            .frame(maxWidth: .infinity, minHeight: 30)
            .background(
                Stanford.workspaceAccent.opacity(Stanford.fillSoft),
                in: RoundedRectangle(cornerRadius: Stanford.radiusSmall)
            )
            .overlay {
                RoundedRectangle(cornerRadius: Stanford.radiusSmall)
                    .strokeBorder(Stanford.workspaceAccent.opacity(Stanford.strokeActive))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// A sentence under the rows it is about.
struct TaskDetailsNote: View {
    let text: String
    var color = Stanford.textSecondary
    var lineLimit: Int? = 4

    var body: some View {
        Text(text)
            .font(Stanford.ui(12))
            .foregroundStyle(color)
            .lineLimit(lineLimit)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(text)
    }
}

/// A small text button inside a group.
struct TaskDetailsVerb: View {
    let title: String
    let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(Stanford.ui(12, weight: .semibold))
            .foregroundStyle(Stanford.workspaceAccent)
    }
}

/// Reads the facts of a group again, beside its title.
struct TaskDetailsRefreshButton: View {
    let isWorking: Bool
    let help: String
    let label: String
    let action: () -> Void

    var body: some View {
        if isWorking {
            ProgressView().controlSize(.mini)
        } else {
            Button(action: action) {
                Image(systemName: "arrow.clockwise")
                    .font(Stanford.ui(11, weight: .semibold))
                    .foregroundStyle(Stanford.textTertiary)
                    .frame(width: 22, height: 22, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(help)
            .accessibilityLabel(label)
        }
    }
}

/// The label of a verb that has a row of its own, such as "Repeat this task…".
struct TaskDetailsVerbRow: View {
    let symbolName: String
    let title: String

    var body: some View {
        HStack(spacing: TaskDetailsLayout.iconSpacing) {
            Image(systemName: symbolName)
                .foregroundStyle(Stanford.textSecondary)
                .frame(width: TaskDetailsLayout.iconWidth)
            Text(title)
                .fontWeight(.semibold)
                .foregroundStyle(Stanford.workspaceAccent)
            Spacer(minLength: 4)
        }
        .font(Stanford.ui(13))
        .frame(maxWidth: .infinity, minHeight: TaskDetailsLayout.rowHeight, alignment: .leading)
        .contentShape(Rectangle())
    }
}

struct TaskDetailsShowAllButton: View {
    let count: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text("Show all (\(count))")
                .font(Stanford.ui(13))
                .foregroundStyle(Stanford.workspaceAccent)
                .padding(.leading, TaskDetailsLayout.textInset)
                .frame(maxWidth: .infinity, minHeight: TaskDetailsLayout.rowHeight, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
