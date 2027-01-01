import SwiftUI
import ASTRAModels

// MARK: - Logo

/// What a logo tile draws: a known brand, or the symbol of the package.
struct CapabilityMark: Equatable, Sendable {
    static let fallbackSymbolName = "puzzlepiece.extension"

    let brand: BrandMark?
    let symbolName: String
    let tint: Tint

    enum Tint: Equatable, Sendable {
        case github, jira, googleCloud, googleDrive, redcap, plain
    }

    init(capabilityID: String, name: String, symbolName: String) {
        brand = BrandMark.resolve(id: capabilityID, name: name)
        self.symbolName = symbolName.isEmpty ? Self.fallbackSymbolName : symbolName
        tint = switch brand {
        case .github: .github
        case .jira: .jira
        case .googleCloud: .googleCloud
        case .googleDrive: .googleDrive
        case nil where "\(capabilityID) \(name)".localizedCaseInsensitiveContains("redcap"): .redcap
        default: .plain
        }
    }

    fileprivate var color: Color {
        switch tint {
        case .github: Color(light: 0x1F2328, dark: 0xF0F3F6)
        case .jira: Color(light: 0x0C66E4, dark: 0x579DFF)
        case .googleCloud: Color(light: 0x3B78E7, dark: 0x8AB4F8)
        case .googleDrive: Color(light: 0x188038, dark: 0x81C995)
        case .redcap: Color(light: 0xB1040E, dark: 0xF28B82)
        case .plain: Stanford.textSecondary
        }
    }
}

/// A capability has a white tile with its logo. A workspace has a filled tile
/// with two letters, so nobody mixes them up.
struct CapabilityLogoTile: View {
    private let mark: CapabilityMark
    private let size: CGFloat

    init(_ mark: CapabilityMark, size: CGFloat = 44) {
        self.mark = mark
        self.size = size
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
        glyph
            .foregroundStyle(mark.color)
            .frame(width: size, height: size)
            .background(Color(light: 0xFFFFFF, dark: 0x34322F), in: shape)
            .overlay { shape.strokeBorder(Color.primary.opacity(Stanford.fillTint)) }
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var glyph: some View {
        if let brand = mark.brand {
            BrandMarkShape(mark: brand).frame(width: size * 0.56, height: size * 0.56)
        } else {
            Image(systemName: mark.symbolName).font(.system(size: size * 0.42, weight: .medium))
        }
    }
}

// MARK: - State

/// The state of a connection, in front of its name.
enum CapabilityStateMark: Equatable, Sendable {
    case works
    case checking
    /// Nobody checked it yet, or there was no answer. That is not a failure.
    case unknown
    case needsYou
    /// Nobody can check it, so it has no state to say.
    case plain

    var label: String {
        switch self {
        case .works: "Works"
        case .checking: "Checking"
        case .unknown: "Not checked"
        case .needsYou: "Needs you"
        case .plain: ""
        }
    }

    fileprivate var symbolName: String {
        switch self {
        case .works: "checkmark.circle.fill"
        case .checking: "circle.dotted"
        case .unknown: "questionmark.circle"
        case .needsYou: "exclamationmark.triangle"
        case .plain: "link"
        }
    }

    fileprivate var color: Color {
        switch self {
        case .works: Stanford.statusHealthy
        case .checking: Stanford.interactive
        case .unknown, .plain: Stanford.textTertiary
        case .needsYou: Stanford.statusWarn
        }
    }
}

struct CapabilityStateIcon: View {
    static let width: CGFloat = 20
    private let mark: CapabilityStateMark

    init(_ mark: CapabilityStateMark) { self.mark = mark }

    var body: some View {
        Image(systemName: mark.symbolName)
            .font(.system(size: 16, weight: .medium))
            .foregroundStyle(mark.color)
            .frame(width: Self.width)
            .accessibilityLabel(mark.label)
            .accessibilityHidden(mark == .plain)
    }
}

// MARK: - Parts of a page

/// A title above one card.
struct CapabilityPart<Trailing: View, Content: View>: View {
    private let title: String
    private let detail: String
    private let trailing: Trailing
    private let content: () -> Content

    init(
        _ title: String, detail: String = "",
        @ViewBuilder trailing: () -> Trailing, @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.detail = detail
        self.trailing = trailing()
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title)
                    .font(Stanford.ui(15, weight: .semibold))
                    .foregroundStyle(Stanford.black)
                    .fixedSize()
                    .accessibilityAddTraits(.isHeader)
                if !detail.isEmpty {
                    Text(detail)
                        .font(Stanford.ui(13))
                        .foregroundStyle(Stanford.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                trailing
            }
            WorkspacePageCard(content: content)
        }
    }
}

extension CapabilityPart where Trailing == EmptyView {
    init(_ title: String, detail: String = "", @ViewBuilder content: @escaping () -> Content) {
        self.init(title, detail: detail, trailing: { EmptyView() }, content: content)
    }
}

/// One setting: its name and what it means on the left, its value on the right.
/// A narrow page puts the value below.
struct CapabilityFormRow<Value: View>: View {
    private let title: String
    private let detail: String
    private let isFirst: Bool
    private let valueWidth: CGFloat?
    private let value: Value

    init(
        _ title: String, detail: String = "", isFirst: Bool = false, valueWidth: CGFloat? = 340,
        @ViewBuilder value: () -> Value
    ) {
        self.title = title
        self.detail = detail
        self.isFirst = isFirst
        self.valueWidth = valueWidth
        self.value = value()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !isFirst { Divider() }
            CapabilityFormRowLayout(valueWidth: valueWidth) {
                text
                HStack(spacing: 12) { value }
            }
            .padding(.vertical, 9)
            .frame(minHeight: detail.isEmpty ? 46 : 58)
        }
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(Stanford.ui(15)).foregroundStyle(Stanford.black)
            if !detail.isEmpty {
                Text(detail).font(Stanford.ui(13)).foregroundStyle(Stanford.textSecondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Text and value side by side, or one above the other. `ViewThatFits` would
/// make two fields, and what a person typed would be lost when the window
/// becomes narrow.
struct CapabilityFormRowLayout: Layout {
    static let minimumTextWidth: CGFloat = 190
    static let spacing: CGFloat = 20
    static let stackedSpacing: CGFloat = 8

    /// Nil: as wide as the value wants to be.
    let valueWidth: CGFloat?

    static func isStacked(width: CGFloat, valueWidth: CGFloat) -> Bool {
        width < minimumTextWidth + spacing + valueWidth
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let wanted = valueWidth ?? subviews[1].sizeThatFits(.unspecified).width
        let width = proposal.width ?? (Self.minimumTextWidth + Self.spacing + wanted)
        guard width.isFinite else {
            let text = subviews[0].sizeThatFits(.unspecified), value = subviews[1].sizeThatFits(.unspecified)
            return CGSize(width: text.width + Self.spacing + wanted, height: max(text.height, value.height))
        }
        if Self.isStacked(width: width, valueWidth: wanted) {
            let text = subviews[0].sizeThatFits(ProposedViewSize(width: width, height: nil))
            let value = subviews[1].sizeThatFits(ProposedViewSize(width: width, height: nil))
            return CGSize(width: width, height: text.height + Self.stackedSpacing + value.height)
        }
        let text = subviews[0].sizeThatFits(ProposedViewSize(width: width - Self.spacing - wanted, height: nil))
        let value = subviews[1].sizeThatFits(ProposedViewSize(width: wanted, height: nil))
        return CGSize(width: width, height: max(text.height, value.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let wanted = valueWidth ?? subviews[1].sizeThatFits(.unspecified).width
        if Self.isStacked(width: bounds.width, valueWidth: wanted) {
            let width = ProposedViewSize(width: bounds.width, height: nil)
            subviews[0].place(at: bounds.origin, proposal: width)
            let top = bounds.minY + subviews[0].sizeThatFits(width).height + Self.stackedSpacing
            subviews[1].place(at: CGPoint(x: bounds.minX, y: top), proposal: width)
        } else {
            subviews[0].place(
                at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
                proposal: ProposedViewSize(width: bounds.width - Self.spacing - wanted, height: nil)
            )
            subviews[1].place(
                at: CGPoint(x: bounds.maxX - wanted, y: bounds.midY), anchor: .leading,
                proposal: ProposedViewSize(width: wanted, height: nil)
            )
        }
    }
}

/// One line in an open row: a gray name, then its value.
struct CapabilityDetailLine<Value: View>: View {
    static var titleWidth: CGFloat { 112 }

    private let title: String
    private let value: Value

    init(_ title: String, @ViewBuilder value: () -> Value) {
        self.title = title
        self.value = value()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .font(Stanford.ui(13))
                .foregroundStyle(Stanford.textSecondary)
                .frame(width: Self.titleWidth, alignment: .leading)
            value
            Spacer(minLength: 0)
        }
        .frame(minHeight: 28)
    }
}

/// A small word on a tint.
struct CapabilityBadge: View {
    enum Style { case quiet, accent }

    private let text: String
    private let style: Style

    init(_ text: String, style: Style = .quiet) {
        self.text = text
        self.style = style
    }

    var body: some View {
        Text(text)
            .font(Stanford.ui(12, weight: .semibold))
            .foregroundStyle(style == .accent ? Stanford.interactive : Stanford.black)
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(
                style == .accent ? Stanford.interactive.opacity(Stanford.fillTint) : Color.primary.opacity(Stanford.fillSoft),
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
            .fixedSize()
    }
}

// MARK: - Workspaces

struct CapabilityWorkspaceRef: Hashable, Identifiable, Sendable {
    let id: UUID
    let name: String
    let tile: WorkspaceTileLook
    let isArchived: Bool

    init(id: UUID, name: String, tile: WorkspaceTileLook? = nil, isArchived: Bool = false) {
        self.id = id
        self.name = name
        self.tile = tile ?? WorkspaceTileLook(name: name, id: id)
        self.isArchived = isArchived
    }

    /// Only for a workspace that is there: it reads the row.
    init(_ workspace: Workspace) { self.init(CapabilityPlace(workspace)) }
}

/// The tiles of the workspaces that use something now, so without the archived
/// ones. The rest is a number; the tooltip and VoiceOver have the names.
struct CapabilityWorkspaceTiles: View {
    /// A tooltip as tall as the screen is no help.
    static let maximumNames = 20

    private let workspaces: [CapabilityWorkspaceRef]
    private let limit: Int

    init(_ workspaces: [CapabilityWorkspaceRef], limit: Int = 4) {
        self.workspaces = workspaces
        self.limit = limit
    }

    /// The tiles, and the number behind them. "+1" would take the place of the
    /// one tile it stands for, so it is never written.
    static func split(_ count: Int, limit: Int) -> (tiles: Int, rest: Int) {
        count <= limit + 1 ? (count, 0) : (limit, count - limit)
    }

    static func names(_ workspaces: [CapabilityWorkspaceRef], separator: String) -> String {
        let shown = workspaces.prefix(maximumNames).map(\.name)
        let rest = workspaces.count - shown.count
        return (shown + (rest > 0 ? ["and \(rest) more"] : [])).joined(separator: separator)
    }

    var body: some View {
        let split = Self.split(workspaces.count, limit: limit)
        HStack(spacing: 4) {
            ForEach(workspaces.prefix(split.tiles)) { WorkspaceTile(look: $0.tile, size: 20) }
            if split.rest > 0 {
                Text("+\(split.rest)").font(Stanford.ui(12)).foregroundStyle(Stanford.textSecondary)
            }
        }
        .fixedSize()
        .help(Self.names(workspaces, separator: "\n"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("On in " + Self.names(workspaces, separator: ", "))
    }
}
