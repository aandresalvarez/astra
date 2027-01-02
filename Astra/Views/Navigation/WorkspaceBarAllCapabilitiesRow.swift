import SwiftUI

/// Opens the page with every capability. It has no number: what is broken shows
/// in the workspace that uses it.
struct WorkspaceBarAllCapabilitiesRow: View {
    static let title = AllCapabilitiesCrumb.rootTitle
    static let symbolName = "puzzlepiece.extension"

    let isSelected: Bool
    var isNarrow = false
    let action: () -> Void

    @Environment(\.workspaceBarContentScheme) private var contentScheme
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            label.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Self.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("WorkspaceBarAllCapabilities")
        .environment(\.colorScheme, isSelected ? contentScheme : .dark)
        .background { WorkspaceBarRowBackground(isSelected: isSelected, isHovered: isHovered) }
        .padding(.leading, WorkspaceBarLayout.leadingInset)
        .onHover { isHovered = $0 }
        .help(Self.title)
    }

    @ViewBuilder
    private var label: some View {
        if isNarrow {
            WorkspaceBarIcon(symbolName: Self.symbolName)
                // The row starts after the inset, so this centers the icon in the bar.
                .padding(.trailing, WorkspaceBarLayout.leadingInset)
                .frame(maxWidth: .infinity)
                .frame(height: WorkspaceBarLayout.narrowIconRowHeight)
        } else {
            HStack(spacing: 10) {
                Image(systemName: Self.symbolName)
                    .font(Stanford.ui(13, weight: .medium))
                    .frame(width: 22)
                Text(Self.title)
                    .font(Stanford.ui(15, weight: isSelected ? .bold : .medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
            }
            .foregroundStyle(Stanford.workspaceFrameText)
            .padding(.leading, WorkspaceBarLayout.rowLeadingPadding)
            .padding(.trailing, WorkspaceBarLayout.rowTrailingPadding)
            .frame(height: Stanford.sidebarWorkspaceRowHeight)
        }
    }
}
