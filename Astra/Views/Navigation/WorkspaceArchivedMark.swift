import SwiftUI

/// Says that a workspace is not in use, next to its name in a list that still
/// has to show it.
struct WorkspaceArchivedMark: View {
    static let word = "Archived"

    var size: CGFloat = 13

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "archivebox")
                .accessibilityHidden(true)
            Text(Self.word)
        }
        .font(Stanford.ui(size))
        .foregroundStyle(Stanford.textSecondary)
        .fixedSize()
    }
}
