import AppKit
import SwiftUI

/// Measures of the workspace bar.
enum WorkspaceBarLayout {
    static let narrowWidth: CGFloat = 76
    /// Room left of a row. The right side has none: the selected row joins the
    /// content there.
    static let leadingInset: CGFloat = 8
    static let rowLeadingPadding: CGFloat = 10
    static let rowTrailingPadding: CGFloat = 14
    static let narrowTileSize: CGFloat = 32
    static let narrowRowHeight: CGFloat = 50
    static let narrowIconRowHeight: CGFloat = 36
    static let iconButtonSize: CGFloat = 28
}

extension Stanford {
    // The bar stands in the sidebar column of a split view. There `.primary`
    // and `Divider` follow the window and not the color scheme set on the bar:
    // in light mode they are black on the dark teal. These follow the scheme,
    // and so does `readingText`, the color of the names.
    static let workspaceBarHover = Color(light: 0x000000, dark: 0xFFFFFF, opacity: 0.05, darkOpacity: 0.09)
    static let workspaceBarLine = Color(light: 0x000000, dark: 0xFFFFFF, opacity: 0.14)
}

struct WorkspaceBarDivider: View {
    var body: some View {
        Rectangle().fill(Stanford.workspaceBarLine).frame(height: 1).accessibilityHidden(true)
    }
}

private struct WorkspaceBarContentSchemeKey: EnvironmentKey {
    static let defaultValue: ColorScheme = .light
}

extension EnvironmentValues {
    /// The color scheme outside the bar. The bar is dark in both modes; the
    /// selected row, and everything that opens over the content, go back to
    /// this one.
    var workspaceBarContentScheme: ColorScheme {
        get { self[WorkspaceBarContentSchemeKey.self] }
        set { self[WorkspaceBarContentSchemeKey.self] = newValue }
    }
}

extension View {
    /// Dark teal in both modes, with content that reads on it.
    func workspaceBarSurface(contentScheme: ColorScheme) -> some View {
        environment(\.colorScheme, .dark)
            .environment(\.workspaceBarContentScheme, contentScheme)
            // Not the top: the bar starts where the title bar ends, so its color
            // would run up over the band with the button that hides the names.
            .background(Stanford.workspaceBarBackground, ignoresSafeAreaEdges: [.horizontal, .bottom])
    }
}

/// The surface of a row. Selected, it has the color of the content area and no
/// corner on the right, so the two read as one piece.
struct WorkspaceBarRowBackground: View {
    let isSelected: Bool
    let isHovered: Bool
    var isFocused = false

    @Environment(\.workspaceBarContentScheme) private var contentScheme

    var body: some View {
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: Stanford.radiusMedium,
            bottomLeadingRadius: Stanford.radiusMedium,
            style: .continuous
        )
        ZStack {
            if isSelected {
                shape.fill(Stanford.canvasBackground).environment(\.colorScheme, contentScheme)
            } else if isHovered {
                shape.fill(Stanford.workspaceBarHover)
            }
            if isFocused {
                shape.strokeBorder(Stanford.focusRing, lineWidth: Stanford.strokeFocusWidth)
            }
        }
    }
}

/// Lets Tab leave a list that takes the arrow keys. SwiftUI keeps it inside a
/// focused scroll view, which would leave the keyboard stuck there.
@MainActor
enum WorkspaceKeyViewLoop {
    /// Shift-Tab arrives as this character, not as a tab with a modifier.
    private static let backTab = KeyEquivalent("\u{19}")
    static let keys: Set<KeyEquivalent> = [.tab, backTab]

    static func leave(_ press: KeyPress) -> KeyPress.Result {
        guard let window = NSApp.currentEvent?.window ?? NSApp.keyWindow else { return .ignored }
        if press.key == backTab || press.modifiers.contains(.shift) {
            window.selectPreviousKeyView(nil)
        } else {
            window.selectNextKeyView(nil)
        }
        return .handled
    }
}

/// A square icon button of the bar.
struct WorkspaceBarIconButton: View {
    let symbolName: String
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            WorkspaceBarIcon(symbolName: symbolName)
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
    }
}

struct WorkspaceBarIcon: View {
    let symbolName: String

    var body: some View {
        Image(systemName: symbolName)
            .font(Stanford.ui(14, weight: .medium))
            .foregroundStyle(Stanford.readingText)
            .frame(width: WorkspaceBarLayout.iconButtonSize, height: WorkspaceBarLayout.iconButtonSize)
            .contentShape(Rectangle())
    }
}
