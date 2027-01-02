import SwiftUI

/// Menu row label for a model choice: readable family/version first, provider
/// metadata next, and the exact `--model` value kept visible underneath.
struct ModelMenuItemLabel: View {
    let presentation: RuntimeModelMenuOptionPresentation
    let isSelected: Bool
    @Environment(\.appMenu) private var menu

    init(presentation: RuntimeModelMenuOptionPresentation, isSelected: Bool) {
        self.presentation = presentation
        self.isSelected = isSelected
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(presentation.title)
                if let subtitle = presentation.subtitle {
                    Text(subtitle)
                        .font(detailFont)
                        .foregroundStyle(Stanford.textSecondary)
                }
                if let detail = presentation.detail {
                    Text(detail)
                        .font(detailFont)
                        .foregroundStyle(Stanford.textSecondary)
                }
            }
            Spacer(minLength: 8)
            if isSelected {
                if menu != nil { MenuCheckmark() } else { Image(systemName: "checkmark") }
            }
        }
        // The menus of Settings are of macOS, which does not read it.
        .padding(.vertical, 5)
    }

    private var detailFont: Font { menu != nil ? Stanford.menuDetailFont : .caption }
}
