import SwiftUI
import AppKit

// Stanford Identity Design System
// https://identity.stanford.edu/design-elements/color/
// https://identity.stanford.edu/design-elements/typography/

enum Stanford {
    // MARK: - Primary Colors
    //
    // Every brand color exposes a dark-mode sibling tuned for contrast on
    // dark backgrounds. Rule of thumb: pump saturation by ~15% and
    // brightness by ~25% so the color reads as "the same hue" to the
    // eye without getting muddy against the canvas (`canvasBackground`).
    //
    // Light hexes are the official Stanford Identity values; dark hexes
    // were picked by eye to pair with a typical macOS dark window.
    static let cardinalRedLightHex: UInt = 0x8C1515
    static let cardinalRed = Color(
        light: cardinalRedLightHex,  // Stanford cardinal
        dark:  0xD93A3A   // readable on dark; still distinctly red
    )
    static let errorRed = Color(
        light: 0xC7351F,  // shifted away from brand cardinal for error states
        dark:  0xFF7058
    )
    static let white = Color.white
    static let black = Color.primary
    static let readingTextLightHex: UInt = 0x2E2D29
    static let readingTextDarkHex: UInt = 0xE7E1D8
    static let warmCanvasLightHex: UInt = 0xF8F6F2
    /// Representative dark content surface — the value AppKit's
    /// `textBackgroundColor` resolves to in dark mode, where panel/empty-state
    /// text actually sits. Used as the dark-mode contrast reference in tests
    /// (a real surface, not pure black, which would be misleadingly lenient
    /// for light-on-dark text).
    static let warmCanvasDarkHex: UInt = cardBackgroundDarkHex
    static let readingText = Color(
        light: readingTextLightHex,  // warm charcoal for long-form reading
        dark:  readingTextDarkHex    // warm off-white tuned for dark surfaces
    )

    // MARK: - Secondary Colors
    static let coolGrey = Color.secondary

    // Tuned low-emphasis text with an AA contrast floor. System `.secondary` /
    // `.tertiary` go too pale on white in light mode (the repo path subtitle
    // and "needs setup" descriptions were sub-AA). BOTH tokens back small
    // (10–12pt) normal-weight text, so BOTH must clear WCAG AA (4.5:1) — there
    // is no "large text" 3:1 exemption here. They clear 4.5:1 against white and
    // the warm light canvas, and against the representative dark canvas
    // (`warmCanvasDarkHex`); `textSecondary` is the higher-emphasis grey,
    // `textTertiary` the lower. Kept warm to match `readingText`. ThemeTests
    // pins both at 4.5:1 in both appearances.
    static let textSecondaryLightHex: UInt = 0x5B5A57  // warm charcoal-grey, ~6:1 on white
    static let textSecondaryDarkHex: UInt = 0xB7B2A9   // ~7.9:1 on the dark canvas
    static let textSecondary = Color(light: textSecondaryLightHex, dark: textSecondaryDarkHex)
    static let textTertiaryLightHex: UInt = 0x6E6B66   // warm grey, ≥4.5:1 on white + warm canvas
    static let textTertiaryDarkHex: UInt = 0x938E85    // ~5.1:1 on the dark canvas (0x1E1E1E)
    static let textTertiary = Color(light: textTertiaryLightHex, dark: textTertiaryDarkHex)
    static let paloAltoGreen = Color(
        light: 0x175E54,  // Stanford green (very dark)
        dark:  0x7AD4BC   // mid-green that holds up on dark
    )
    static let bay = Color(
        light: 0x6FA287,
        dark:  0x8FC2A7
    )
    static let sky = Color(
        light: 0x0098DB,
        dark:  0x5CB8E8
    )
    static let lagunitaLightHex: UInt = 0x007C92
    static let lagunitaDarkHex: UInt = 0x4AB5C9
    /// `NSColor` twin of `lagunita`, for AppKit views that would otherwise fall back
    /// to the user's System Settings accent (syntax colors, text selection).
    static let lagunitaNSColor = NSColor.stanford(light: lagunitaLightHex, dark: lagunitaDarkHex)
    static let lagunita = Color(nsColor: lagunitaNSColor)
    static let poppy = Color(
        light: 0xE98300,
        dark:  0xFFA84D
    )
    static let illuminating = Color(
        light: 0xFEC51D,
        dark:  0xFFD65C
    )
    static let plum = Color(
        light: 0x620059,
        dark:  0xB062A8
    )

    // MARK: - Neutral Colors
    static let stone = Color(
        light: 0xD2C295,
        dark:  0x6A5F48
    )
    static let sandstone = Color(
        light: 0xB6B1A9,
        dark:  0x5A5651
    )
    static let driftwood = Color(
        light: 0xB3995D,
        dark:  0x8A7547
    )

    // MARK: - Semantic Task Colors
    static let queued = sandstone
    static let running = lagunita
    static let pendingUser = poppy
    static let completed = paloAltoGreen
    static let failed = errorRed
    static let cancelled = coolGrey

    // MARK: - Semantic Status Colors
    //
    // Use these for health / preflight / diagnostic UI instead of
    // reaching for raw SwiftUI `.green` / `.orange` / `.red`, which don't
    // carry brand hues and look like system surfaces.
    static let statusHealthy = paloAltoGreen
    static let statusWarn = poppy
    static let statusError = errorRed
    static let statusInfo = sky

    // MARK: - Semantic UI Colors
    static let diffAdded = paloAltoGreen
    static let diffRemoved = errorRed
    static let tools = plum
    // Canonical interaction accent for the whole app. The scene-level
    // `.tint(Stanford.interactive)` in ASTRAApp flows this into every
    // default-tinted control (pills, segmented pickers, focus rings), so
    // `interactive`, `focusRing`, and `link` deliberately share one hue.
    // `cardinalRed` is reserved for the brand mark and genuine errors;
    // `sky` remains available as `statusInfo`.
    static let interactive = lagunita
    static let interactiveNSColor = lagunitaNSColor
    /// Selected-text fill for `NSTextView`, whose default is the system accent.
    static let textSelectionNSColor = NSColor.stanford(light: lagunitaLightHex, dark: lagunitaDarkHex, opacity: 0.30)
    static var textSelectionAttributes: [NSAttributedString.Key: Any] { [.backgroundColor: textSelectionNSColor] }
    static let scrim = Color.black
    static let focusRing = lagunita
    static let link = lagunita
    static let selectionFill = Color.primary.opacity(0.075)

    // MARK: - Global UI Scale

    nonisolated(unsafe) private static var _cachedUIScale: Double?

    /// Persisted scale factor for ⌘+/⌘- font & icon sizing (0.7–1.5)
    static var uiScale: Double {
        get {
            if let cached = _cachedUIScale { return cached }
            let v = UserDefaults.standard.double(forKey: "appUIScale")
            let result = v < 0.1 ? 1.0 : min(max(v, 0.7), 1.5)
            _cachedUIScale = result
            return result
        }
        set {
            let clamped = min(max(newValue, 0.7), 1.5)
            _cachedUIScale = clamped
            UserDefaults.standard.set(clamped, forKey: "appUIScale")
        }
    }

    static func scaled(_ size: CGFloat) -> CGFloat {
        size * CGFloat(uiScale)
    }

    // MARK: - Stanford Identity Typefaces
    // Primary: Source Sans 3 (UI/body), Source Serif 4 (headings/excerpts)
    // Accent: Roboto Mono (code)
    // Tracking: use platform-default optical kerning; do not add letter spacing.
    // Leading: point size + 2–4pt
    // https://identity.stanford.edu/design-elements/typography/

    static let sansFamily = "Source Sans 3"
    static let serifFamily = "Source Serif 4"
    static let monoFamily = "Roboto Mono"

    private static func brandFont(
        family: String,
        size: CGFloat,
        weight: Font.Weight,
        fallbackDesign: Font.Design = .default
    ) -> Font {
        if NSFontManager.shared.availableFontFamilies.contains(family) {
            return .custom(family, size: size).weight(weight)
        }
        return .system(size: size, weight: weight, design: fallbackDesign)
    }

    // MARK: - Typography Helpers

    private static let approvedFontSizes: [CGFloat] = [
        10, 11, 12, 13, 14, 15, 16, 17, 18, 20, 22, 28, 36, 48, 56
    ]

    private static func normalizedFontSize(_ requestedSize: CGFloat, minimum: CGFloat = 10) -> CGFloat {
        let clamped = max(requestedSize, minimum)
        return approvedFontSizes.min(by: { abs($0 - clamped) < abs($1 - clamped) }) ?? clamped
    }

    static func ui(
        _ size: CGFloat,
        weight: Font.Weight = .regular,
        design: Font.Design = .default,
        minimum: CGFloat = 10
    ) -> Font {
        let finalSize = scaled(normalizedFontSize(size, minimum: minimum))
        if design == .monospaced {
            return brandFont(family: monoFamily, size: finalSize, weight: weight, fallbackDesign: .monospaced)
        }
        if design == .serif {
            return brandFont(family: serifFamily, size: finalSize, weight: weight, fallbackDesign: .serif)
        }
        if design == .rounded {
            return .system(size: finalSize, weight: weight, design: .rounded)
        }
        return brandFont(family: sansFamily, size: finalSize, weight: weight)
    }

    static func heading(_ size: CGFloat = 22, weight: Font.Weight = .semibold) -> Font {
        let finalSize = scaled(normalizedFontSize(size))
        return brandFont(family: serifFamily, size: finalSize, weight: weight, fallbackDesign: .serif)
    }

    static func body(_ size: CGFloat = 15) -> Font {
        ui(size)
    }

    static func caption(_ size: CGFloat = 13) -> Font {
        ui(size, minimum: 10)
    }

    static func mono(_ size: CGFloat = 14) -> Font {
        ui(size, design: .monospaced, minimum: 10)
    }

    static let chatBodyPointSize: CGFloat = 16
    static let chatBodyLineSpacing: CGFloat = 4
    static let chatCompactLineSpacing: CGFloat = 3
    /// Chat prose fills narrower columns and grows to a generous reading
    /// measure on wide windows. Tables and code use the full column width.
    static let chatParagraphMaxWidth: CGFloat = 1_000
    /// Subtle chip behind inline code runs; `Color.primary`-derived so it
    /// adapts to both appearances without a bespoke asset.
    static let inlineCodeBackground = Color.primary.opacity(0.065)

    static func chatBody(_ size: CGFloat = chatBodyPointSize) -> Font {
        ui(size)
    }

    static func chatMeta(_ size: CGFloat = 11) -> Font {
        caption(size)
    }

    static func chatSection(_ size: CGFloat = 12) -> Font {
        caption(size)
    }

    static func chatRaw(_ size: CGFloat = 12) -> Font {
        mono(size)
    }

    static func documentExcerpt(_ size: CGFloat = 15) -> Font {
        ui(size, design: .serif)
    }

    /// Keep letter spacing neutral in app UI; platform optical kerning handles readability.
    static func bodyTracking(for fontSize: CGFloat) -> CGFloat {
        0
    }

    // MARK: - Radii Scale
    // Small (6) → controls; Medium (8) → cards/inputs; Large (12) → feature cards. Use nestedRadius() for inset shapes.
    static let radiusSmall: CGFloat = 6
    static let radiusMedium: CGFloat = 8
    static let radiusLarge: CGFloat = 12

    static func nestedRadius(outer: CGFloat, inset: CGFloat) -> CGFloat {
        max(outer - inset, 2)
    }

    // MARK: - Stroke Scale
    //
    // Every border snaps to one of five steps. The strength steps are
    // opacities, so they pair with `Color.primary` (neutral) or a tint:
    // Subtle (0.06) → rows, chips, and dividers nested inside a card;
    // Rest (0.08) → cards, inputs, pills; Separator → `Divider()` and every
    // line between window regions; Active (0.22) → selected or state-tinted;
    // Focus (0.36 at 1.5pt) → text-entry focus, drop targets, and errors.
    // Keyboard focus rings keep `focusRing` at full strength for
    // accessibility. ThemeTests scans the views for raw stroke opacities.
    static let strokeSubtle: Double = 0.06
    static let strokeRest: Double = 0.08
    static let strokeActive: Double = 0.22
    static let strokeFocus: Double = 0.36
    static let strokeFocusWidth: CGFloat = 1.5
    static let borderSubtle = Color.primary.opacity(strokeSubtle)
    static let borderRest = Color.primary.opacity(strokeRest)
    /// The system separator (10% in both appearances): the line `Divider()`
    /// draws, for hand-drawn region edges and the sidebar's split divider.
    static let separator = Color(nsColor: .separatorColor)

    // MARK: - Fill Scale
    //
    // Interaction and wash fills, paired like the stroke scale with
    // `Color.primary` or a tint: Soft (0.06) → resting soft controls, hint
    // boxes, and hover; Pressed (0.12) → a pressed neutral control; Tint
    // (0.10) → selected rows, active toggles, badges, and notices in any
    // tint; Tint pressed (0.16) → a pressed tinted control.
    static let fillSoft: Double = 0.06
    static let fillPressed: Double = 0.12
    static let fillTint: Double = 0.10
    static let fillTintPressed: Double = 0.16

    // MARK: - Density Tokens

    static func density(_ value: CGFloat) -> CGFloat {
        round(scaled(value))
    }

    static var taskRowHeight: CGFloat { density(46) }
    // 36 = exact fit for WorkspaceRowActions' always-present 24pt accessory
    // slot + the row's 12pt vertical padding (6+6). Was 44, which centered
    // the row's content with ~8pt of dead air above and below — that slack
    // was what made the workspace list read as looser than the New
    // task/New app command column above it. The floor is clamped UNSCALED:
    // those accessory frames and paddings are fixed literals that don't
    // follow uiScale, so a Decrease Size step below 1.0 would otherwise
    // shrink the row's fixed frame under its own content and clip the
    // star/ellipsis/new-task hover glyphs top and bottom.
    static var sidebarWorkspaceRowHeight: CGFloat { max(density(36), 36) }
    static var sidebarSectionHeaderHeight: CGFloat { density(30) }
    // minHeight (not fixed), so this only raises the floor for single-line
    // rows (chat threads, published apps) — two-line rows (a subtitle, or
    // a draft/disabled/blocked app) already render taller than 34 from
    // their own content and are unaffected.
    static var sidebarThreadRowHeight: CGFloat { density(34) }
    // Fixed height, and schedule rows are unconditionally two lines (name
    // + frequency/workspace meta) — 40 is already close to that content's
    // natural floor, so this one doesn't shrink with the rest; doing so
    // would clip the second line.
    static var sidebarScheduleRowHeight: CGFloat { density(40) }
    static var sidebarBadgeHeight: CGFloat { density(18) }
    static var sidebarBadgeMinWidth: CGFloat { density(18) }
    static var sidebarBadgeHorizontalPadding: CGFloat { density(6) }
    static var sidebarBadgeCornerRadius: CGFloat { density(9) }
    static var sidebarAccessoryControlSize: CGFloat { density(18) }
    static var sidebarWorkspaceAccessoryTopInset: CGFloat { density(1) }
    static var railSectionSpacing: CGFloat { density(14) }
    static var railPanelSpacing: CGFloat { density(18) }
    static var railSectionContentSpacing: CGFloat { density(10) }
    static var railListSpacing: CGFloat { density(6) }
    static var railContentPadding: CGFloat { density(16) }
    static var railCardPadding: CGFloat { density(10) }
    static var railInlineCardPadding: CGFloat { density(8) }
    static var railBadgeHeight: CGFloat { density(18) }
    static var railBadgeMinWidth: CGFloat { density(18) }
    static var railBadgeHorizontalPadding: CGFloat { density(6) }
    static var railBadgeVerticalPadding: CGFloat { density(2) }
    static var railBadgeCornerRadius: CGFloat { density(9) }
    static var railCardCornerRadius: CGFloat { density(radiusLarge) }
    static var railCompactCardCornerRadius: CGFloat { density(radiusMedium) }
    static var railIconFrame: CGFloat { density(24) }
    static var railHeaderIconFrame: CGFloat { density(30) }
    static var railHeaderTopPadding: CGFloat { density(14) }
    static var railHeaderBottomPadding: CGFloat { density(10) }
    static var railTabStripSpacing: CGFloat { density(2) }
    static var railTabStripPadding: CGFloat { density(4) }
    static var railTabButtonVerticalPadding: CGFloat { density(7) }
    static var railTabOuterHorizontalPadding: CGFloat { density(14) }
    static var railTabBottomPadding: CGFloat { density(10) }
    static var railActionRowHeight: CGFloat { density(40) }
    static var railResourceRowHeight: CGFloat { density(42) }
    static var railCompactRowHeight: CGFloat { density(30) }
    static var railInfoLabelWidth: CGFloat { density(64) }
    static var inspectorLabelWidth: CGFloat { density(72) }

    // MARK: - Backgrounds
    //
    // The window canvas and the sidebar are fixed colors, not "whatever macOS
    // paints". `windowBackgroundColor` takes the wallpaper's tint and the
    // sidebar's source-list vibrancy samples whatever sits behind the window,
    // so one build drew the dark canvas as #282828, #3A3A3A and #414141 and the
    // sidebar warm on one Mac and cool on another. The values below are the
    // reference render; ThemeTests pins them and the AA contrast of the text
    // tokens against them. That contrast bounds the sidebar: `textTertiary`
    // only clears 4.5:1 on a dark surface at or below #282828 and a light one
    // at or above #EFEFEF, so the sidebar sits one quiet step toward each
    // pole (darker in dark mode, lighter in light) instead of lifting away
    // from the canvas. Cards and fields are fixed too: the values macOS 26 resolves
    // `textBackgroundColor` / `controlBackgroundColor` to, pinned so an older macOS
    // (whose values differ) draws the same UI. Panels, header bars and the shelf
    // use the canvas; floating menus and overlays use the card surface. Nothing in
    // `Astra/Views` reads a system background or a `Material` (ThemeTests scans).
    static let canvasBackgroundLightHex: UInt = 0xEFEFEF
    static let canvasBackgroundDarkHex: UInt = 0x282828
    static let sidebarBackgroundLightHex: UInt = 0xF4F4F4
    static let sidebarBackgroundDarkHex: UInt = 0x242424
    static let cardBackgroundLightHex: UInt = 0xFFFFFF
    static let cardBackgroundDarkHex: UInt = 0x1E1E1E
    /// `NSColor` twin of `canvasBackground`, for AppKit owners such as the window.
    static let canvasNSColor = NSColor.stanford(light: canvasBackgroundLightHex, dark: canvasBackgroundDarkHex)
    static let canvasBackground = Color(nsColor: canvasNSColor)
    /// `NSColor` twin of `sidebarBackground`, for the AppKit column backing.
    static let sidebarNSColor = NSColor.stanford(light: sidebarBackgroundLightHex, dark: sidebarBackgroundDarkHex)
    static let sidebarBackground = Color(nsColor: sidebarNSColor)
    /// Sheets and panels sit on the same canvas as the detail column.
    static let panelBackground = canvasBackground
    static let cardNSColor = NSColor.stanford(light: cardBackgroundLightHex, dark: cardBackgroundDarkHex)
    static let cardBackground = Color(nsColor: cardNSColor)
    /// Control and field wells; the same fixed surface as a card.
    static let fog = cardBackground

    // MARK: - Composer Surface
    //
    // The chat canvas is `canvasBackground`, not `cardBackground`, so an opaque
    // composer fill reads as a white slab in light mode and a dark hole in dark mode. A translucent white wash lifts
    // the composer one quiet step above the canvas in BOTH appearances;
    // keyboard focus is carried by the lagunita stroke, not by the fill.
    static let composerSurface = Color(light: 0xFFFFFF, dark: 0xFFFFFF, opacity: 0.5, darkOpacity: 0.05)
    static let composerSurfaceFocused = Color(light: 0xFFFFFF, dark: 0xFFFFFF, opacity: 0.7, darkOpacity: 0.07)
}

// MARK: - Color Extension for Hex

extension Color {
    /// Build a solid `Color` from a 24-bit RGB hex value. No dark-mode
    /// adaptation — prefer `Color(light:dark:)` for brand tokens.
    init(hex: UInt, opacity: Double = 1.0) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: opacity
        )
    }

    /// Build a `Color` that renders `light` in .light mode and `dark` in
    /// .dark mode, selected by the current `NSAppearance` at draw time.
    /// This is how every brand hue in `Stanford` composes its dark
    /// variant — when macOS flips appearance, AppKit re-resolves the
    /// dynamic color on our behalf. `darkOpacity` overrides `opacity` in
    /// .dark mode, for washes that need a different strength per appearance.
    init(light: UInt, dark: UInt, opacity: Double = 1.0, darkOpacity: Double? = nil) {
        self.init(nsColor: .stanford(light: light, dark: dark, opacity: opacity, darkOpacity: darkOpacity))
    }
}

extension NSColor {
    /// The dynamic `NSColor` behind `Color(light:dark:)`, exposed so AppKit
    /// owners (the window background) resolve the same value the SwiftUI
    /// surfaces do, per appearance, at draw time.
    static func stanford(light: UInt, dark: UInt, opacity: Double = 1.0, darkOpacity: Double? = nil) -> NSColor {
        NSColor(name: nil) { appearance in
            let wantsDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let hex = wantsDark ? dark : light
            return NSColor(
                srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green:   CGFloat((hex >>  8) & 0xFF) / 255,
                blue:    CGFloat((hex >>  0) & 0xFF) / 255,
                alpha:   CGFloat(wantsDark ? (darkOpacity ?? opacity) : opacity)
            )
        }
    }
}

// MARK: - Stanford View Modifiers

// MARK: - AppKit faces and colours

/// The AppKit twins of the chat's SwiftUI fonts and colours, for text that
/// TextKit sets (`MarkdownProseView`). Each is derived from the same family,
/// size, scale and hex values as its SwiftUI counterpart above.
extension Stanford {
    static func nsFont(
        _ size: CGFloat,
        weight: NSFont.Weight = .regular,
        design: Font.Design = .default,
        minimum: CGFloat = 10
    ) -> NSFont {
        let finalSize = scaled(normalizedFontSize(size, minimum: minimum))
        if design == .monospaced {
            return brandNSFont(family: monoFamily, size: finalSize, weight: weight)
                ?? .monospacedSystemFont(ofSize: finalSize, weight: weight)
        }
        if design == .serif {
            return brandNSFont(family: serifFamily, size: finalSize, weight: weight)
                ?? systemNSFont(size: finalSize, weight: weight, design: .serif)
        }
        return brandNSFont(family: sansFamily, size: finalSize, weight: weight)
            ?? .systemFont(ofSize: finalSize, weight: weight)
    }

    static func nsHeading(_ size: CGFloat = 22, weight: NSFont.Weight = .semibold) -> NSFont {
        let finalSize = scaled(normalizedFontSize(size))
        return brandNSFont(family: serifFamily, size: finalSize, weight: weight)
            ?? systemNSFont(size: finalSize, weight: weight, design: .serif)
    }

    private static func brandNSFont(family: String, size: CGFloat, weight: NSFont.Weight) -> NSFont? {
        guard NSFontManager.shared.availableFontFamilies.contains(family) else { return nil }
        // NSFontManager's scale: 5 is regular, 6 medium, 8 semibold, 9 bold.
        let value = weight.rawValue
        let managerWeight = value >= NSFont.Weight.bold.rawValue ? 9
            : value >= NSFont.Weight.semibold.rawValue ? 8
            : value >= NSFont.Weight.medium.rawValue ? 6 : 5
        return NSFontManager.shared.font(withFamily: family, traits: [], weight: managerWeight, size: size)
    }

    private static func systemNSFont(size: CGFloat, weight: NSFont.Weight, design: NSFontDescriptor.SystemDesign) -> NSFont {
        let base = NSFont.systemFont(ofSize: size, weight: weight)
        return base.fontDescriptor.withDesign(design).flatMap { NSFont(descriptor: $0, size: size) } ?? base
    }

    static let readingTextNSColor = NSColor.stanford(light: readingTextLightHex, dark: readingTextDarkHex)
    /// `coolGrey.opacity(0.72)`: a list marker.
    static let listMarkerNSColor = NSColor.stanfordScaling(.secondaryLabelColor, alpha: 0.72)
    /// `inlineCodeBackground`.
    static let inlineCodeBackgroundNSColor = NSColor.stanfordScaling(.labelColor, alpha: 0.065)
}

extension NSColor {
    /// A system colour at a fraction of its own opacity, resolved per
    /// appearance at draw time, as `Color.opacity` does.
    static func stanfordScaling(_ color: NSColor, alpha: CGFloat) -> NSColor {
        NSColor(name: nil) { appearance in
            var resolved = color
            appearance.performAsCurrentDrawingAppearance {
                resolved = color.usingColorSpace(.sRGB) ?? color
            }
            return resolved.withAlphaComponent(resolved.alphaComponent * alpha)
        }
    }
}

struct StanfordCardStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding()
            .background(Stanford.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: Stanford.radiusMedium))
            .overlay(
                RoundedRectangle(cornerRadius: Stanford.radiusMedium)
                    .stroke(Stanford.borderRest, lineWidth: 1)
            )
    }
}

struct StanfordButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    var isPrimary: Bool = true
    var color: Color = Stanford.interactive

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: Stanford.radiusSmall, style: .continuous)

        configuration.label
            .font(Stanford.body(15).weight(.medium))
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .background(backgroundColor)
            .foregroundStyle(foregroundColor)
            .clipShape(shape)
            .overlay(
                shape
                    .stroke(strokeColor, lineWidth: 1)
            )
            .contentShape(shape)
            .opacity(configuration.isPressed && isEnabled ? 0.8 : 1.0)
    }

    private var backgroundColor: Color {
        if !isEnabled {
            return Stanford.fog.opacity(0.85)
        }
        return isPrimary ? color : Stanford.cardBackground
    }

    private var foregroundColor: Color {
        if !isEnabled {
            return Stanford.coolGrey.opacity(0.82)
        }
        return isPrimary ? .white : Stanford.black
    }

    private var strokeColor: Color {
        if !isEnabled {
            return Stanford.borderSubtle
        }
        return isPrimary ? color.opacity(0) : Stanford.borderRest
    }
}

/// The Subtle stroke step as a divider, for rows and columns inside a card,
/// table, or menu. Breaks between regions use the system `Divider()`. The
/// vertical axis fills the height it is proposed, so place it where that
/// height is known (a row overlay), not in a vertically unbounded stack.
struct SubtleDivider: View {
    var axis: Axis = .horizontal

    var body: some View {
        Rectangle()
            .fill(Stanford.borderSubtle)
            .frame(width: axis == .vertical ? 1 : nil, height: axis == .horizontal ? 1 : nil)
    }
}

extension View {
    func stanfordCard() -> some View {
        modifier(StanfordCardStyle())
    }

    /// A flat card: `fill` under a hairline stroke, identical on every macOS
    /// version. This replaced Liquid Glass, which drew a translucent slab on
    /// macOS 26 and a near-empty wash on earlier versions.
    func cardSurface(
        cornerRadius: CGFloat = 10,
        fill: Color = Stanford.cardBackground,
        strokeOpacity: Double = Stanford.strokeSubtle
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return background(shape.fill(fill))
            .overlay {
                if strokeOpacity > 0 {
                    shape.stroke(Color.primary.opacity(strokeOpacity), lineWidth: 1)
                }
            }
    }

    func softHorizontalTransition(height: CGFloat = 10) -> some View {
        SoftHorizontalTransition(height: height)
    }
}

struct SoftHorizontalTransition: View {
    let height: CGFloat

    var body: some View {
        LinearGradient(
            colors: [Color.primary.opacity(0.06), Color.clear],
            startPoint: .bottom,
            endPoint: .top
        )
        .frame(height: height)
        .allowsHitTesting(false)
    }
}
