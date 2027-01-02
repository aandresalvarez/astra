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
    /// One gray for secondary text: the system's own is paler than it.
    static let coolGrey = textSecondary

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
    static let textSecondaryNSColor = NSColor.stanford(light: textSecondaryLightHex, dark: textSecondaryDarkHex)
    static let textSecondary = Color(nsColor: textSecondaryNSColor)
    static let textTertiaryLightHex: UInt = 0x6E6B66   // warm grey, ≥4.5:1 on white + warm canvas
    static let textTertiaryDarkHex: UInt = 0x938E85    // ~5.1:1 on the dark canvas (0x1E1E1E)
    static let textTertiaryNSColor = NSColor.stanford(light: textTertiaryLightHex, dark: textTertiaryDarkHex)
    static let textTertiary = Color(nsColor: textTertiaryNSColor)
    static let paloAltoGreen = Color(
        light: 0x175E54,  // Stanford green (very dark)
        dark:  0x7AD4BC   // mid-green that holds up on dark
    )
    static let bay = Color(
        light: 0x6FA287,
        dark:  0x8FC2A7
    )
    static let skyLightHex: UInt = 0x0072A6
    /// Sky, darker in light mode for the same reason as `poppy` (the brand's is
    /// 0x0098DB).
    static let sky = Color(
        light: skyLightHex,
        dark:  0x5CB8E8
    )
    static let lagunitaLightHex: UInt = 0x007C92
    static let lagunitaDarkHex: UInt = 0x4AB5C9
    static let lagunita = Color(light: lagunitaLightHex, dark: lagunitaDarkHex)
    static let poppyLightHex: UInt = 0xBA5300
    /// Poppy, darker in light mode (the brand's is 0xE98300): it is the color of
    /// short texts and stands behind white words, and both need 4.5:1.
    static let poppy = Color(
        light: poppyLightHex,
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
    // `lagunita` is what runs, and a color of data.
    static let interactive = workspaceAccent
    static let interactiveNSColor = workspaceAccentNSColor
    /// Selected-text fill for `NSTextView`, whose default is the system accent.
    static let textSelectionNSColor = NSColor.stanford(light: workspaceAccentLightHex, dark: workspaceAccentDarkHex, opacity: 0.30)
    static var textSelectionAttributes: [NSAttributedString.Key: Any] { [.backgroundColor: textSelectionNSColor] }
    static let scrim = Color.black
    static let focusRing = workspaceAccent
    static let link = workspaceAccent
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
    // Primary: Source Sans 3 (UI/body/titles), Source Serif 4 (headings and excerpts of documents)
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

    /// A heading inside a document: an answer, a file, the context of a workspace.
    /// The app's own titles use `pageTitle`.
    static func heading(_ size: CGFloat = 22, weight: Font.Weight = .semibold) -> Font {
        let finalSize = scaled(normalizedFontSize(size))
        return brandFont(family: serifFamily, size: finalSize, weight: weight, fallbackDesign: .serif)
    }

    /// The title of a page, a window or a sheet: the letter of the header over them.
    static func pageTitle(_ size: CGFloat = 22) -> Font {
        ui(size, weight: .semibold)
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
    // Rest (0.16) → cards, inputs, pills, which are as white as the page they
    // stand on; Separator → `Divider()` and every line between window regions; Active (0.22) → selected or state-tinted;
    // Focus (0.36 at 1.5pt) → text-entry focus, drop targets, and errors.
    // Keyboard focus rings keep `focusRing` at full strength for
    // accessibility. ThemeTests scans the views for raw stroke opacities.
    static let strokeSubtle: Double = 0.06
    static let strokeRest: Double = 0.16
    static let strokeActive: Double = 0.22
    static let strokeFocus: Double = 0.36
    static let strokeFocusWidth: CGFloat = 1.5
    static let borderSubtle = Color.primary.opacity(strokeSubtle)
    static let borderRest = Color.primary.opacity(strokeRest)
    /// The system separator (10% in both appearances): the line `Divider()`
    /// draws, for hand-drawn region edges.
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
    // 36 = exact fit for the row's 24pt options button + 6pt above and below.
    // The floor is clamped UNSCALED: that frame is a fixed literal that doesn't
    // follow uiScale, so a Decrease Size step below 1.0 would otherwise shrink
    // the row under its own content.
    static var sidebarWorkspaceRowHeight: CGFloat { max(density(36), 36) }

    // MARK: - Backgrounds
    //
    // The window canvas is a fixed color, not "whatever macOS paints".
    // `windowBackgroundColor` takes the wallpaper's tint, so one build drew the
    // dark canvas as #282828, #3A3A3A and #414141. The values below are the
    // reference render; ThemeTests pins them and the AA contrast of the text
    // tokens against them. `textTertiary` only clears 4.5:1 on a dark surface at
    // or below #282828 and a light one at or above #EFEFEF. The workspace bar
    // has its own fixed color (`workspaceBarBackground`).
    // Cards and fields are fixed too: the values macOS 26 resolves
    // `textBackgroundColor` / `controlBackgroundColor` to, pinned so an older macOS
    // (whose values differ) draws the same UI. Panels, header bars and the shelf
    // use the canvas; floating menus and overlays use the card surface. Nothing in
    // `Astra/Views` reads a system background or a `Material` (ThemeTests scans).
    static let canvasBackgroundLightHex: UInt = 0xEFEFEF
    static let canvasBackgroundDarkHex: UInt = 0x282828
    static let cardBackgroundLightHex: UInt = 0xFFFFFF
    static let cardBackgroundDarkHex: UInt = 0x1E1E1E
    /// `NSColor` twin of `canvasBackground`, for AppKit owners such as the window.
    static let canvasNSColor = NSColor.stanford(light: canvasBackgroundLightHex, dark: canvasBackgroundDarkHex)
    static let canvasBackground = Color(nsColor: canvasNSColor)
    /// The windows that open over a page look like it: white in light mode, and
    /// the canvas in dark mode.
    static let panelBackground = workspaceContent
    static let cardNSColor = NSColor.stanford(light: cardBackgroundLightHex, dark: cardBackgroundDarkHex)
    static let cardBackground = Color(nsColor: cardNSColor)
    /// A quiet area on a page or in a card: code, a notice, a header row. The page
    /// is as white as a card, so in light mode this is one step darker than both.
    static let fog = Color(light: workspaceShelfLightHex, dark: cardBackgroundDarkHex)

    // MARK: - Composer Surface
    //
    // The chat canvas is `canvasBackground`, not `cardBackground`, so an opaque
    // composer fill reads as a white slab in light mode and a dark hole in dark mode. A translucent white wash lifts
    // the composer one quiet step above the canvas in BOTH appearances;
    // keyboard focus is carried by the accent stroke, not by the fill.
    static let composerSurface = Color(light: 0xFFFFFF, dark: 0xFFFFFF, opacity: 0.5, darkOpacity: 0.05)
    static let composerSurfaceFocused = Color(light: 0xFFFFFF, dark: 0xFFFFFF, opacity: 0.7, darkOpacity: 0.07)
}

// MARK: - Workspace Navigation
//
// The colors of the window with the green frame. They are here with the rest,
// so one file changes the look; the views only name them (ThemeTests scans).
extension Stanford {
    // MARK: Frame, sheet and shelf
    static let workspaceFrameHex: UInt = 0x00503F
    /// One deep green for both modes, so the frame never reads as content.
    static let workspaceBarBackground = Color(light: workspaceFrameHex, dark: workspaceFrameHex)
    static let workspaceBarBackgroundNSColor = NSColor.stanford(light: workspaceFrameHex, dark: workspaceFrameHex)

    static let workspaceContentLightHex: UInt = 0xFFFFFF
    static let workspaceContentDarkHex: UInt = canvasBackgroundDarkHex
    /// The sheet: pages, tasks, and the selected row that is joined to it.
    static let workspaceContent = Color(light: workspaceContentLightHex, dark: workspaceContentDarkHex)

    static let workspaceShelfLightHex: UInt = 0xF7F7F7
    static let workspaceShelfDarkHex: UInt = 0x222222
    /// The shelf, one quiet step beside the page, with its selected tab.
    static let workspaceShelfBackground = Color(light: workspaceShelfLightHex, dark: workspaceShelfDarkHex)

    static let workspaceAccentLightHex: UInt = 0x00664F
    static let workspaceAccentDarkHex: UInt = 0x4CC9A4
    /// The accent of the app, which goes with the green frame.
    static let workspaceAccent = Color(nsColor: workspaceAccentNSColor)
    /// For AppKit views that would otherwise fall back to the user's System
    /// Settings accent (syntax colors, text selection).
    static let workspaceAccentNSColor = NSColor.stanford(light: workspaceAccentLightHex, dark: workspaceAccentDarkHex)

    /// White on the frame. In a selected row, which has the color of the
    /// sheet, it is the color of text there.
    static let workspaceFrameText = Color(light: readingTextLightHex, dark: 0xFFFFFF)
    static let workspaceFrameSecondaryText = Color(light: textSecondaryLightHex, dark: 0xC9DDD7)
    /// The mark of new results and the count of tasks that wait for the person.
    static let workspaceFrameNewResult = Color(light: 0x0072A6, dark: 0x2BE4F2)
    static let workspaceFrameAttention = Color(light: 0xFFE14A, dark: 0xFFE14A)
    static let workspaceFrameCountHex: UInt = 0x2A8567
    /// Behind the white number beside the name of a page. It says how many
    /// there are, and nothing that waits.
    static let workspaceFrameCount = Color(light: workspaceFrameCountHex, dark: workspaceFrameCountHex)
    /// The edge of a card or a field. The sheet is as white as they are, so
    /// the edge alone sets them apart.
    static let workspaceBorder = borderRest

    // MARK: Bar
    // The bar stands in the sidebar column of a split view. There `.primary`
    // and `Divider` follow the window and not the color scheme set on the bar:
    // in light mode they are black on the dark green. These follow the scheme,
    // and so does `workspaceFrameText`, the color of the names.
    static let workspaceBarHover = Color(light: 0x000000, dark: 0xFFFFFF, opacity: 0.05, darkOpacity: 0.09)
    static let workspaceBarLine = Color(light: 0x000000, dark: 0xFFFFFF, opacity: 0.14)

    // MARK: Workspace tiles
    static let workspaceTileBlue = sky
    static let workspaceTileText = Color(light: 0xFFFFFF, dark: 0x111111)
    /// Mint on the green bar, which is dark in both modes, and the green of the
    /// frame on the sheet.
    static let workspaceTileGreen = Color(light: 0x00593F, dark: 0x3CC79C)

    // MARK: Menus
    /// Floating menus use the card surface: white, and near black in dark mode.
    static let menuBackground = cardBackground
    /// A row under the pointer, one step lighter than `selectionFill`.
    static let hoverFill = Color.primary.opacity(0.04)

    // MARK: Actions that cannot be undone
    /// White words need a dark red in both modes.
    static let destructiveFill = Color(light: 0xB1040E, dark: 0xC5372F)

    // MARK: Logos of services
    //
    // Their own brand colors, one step lighter in dark mode.
    static let logoTileBackground = Color(light: 0xFFFFFF, dark: 0x34322F)
    static let logoGitHub = Color(light: 0x1F2328, dark: 0xF0F3F6)
    static let logoJira = Color(light: 0x0C66E4, dark: 0x579DFF)
    static let logoGoogleCloud = Color(light: 0x3B78E7, dark: 0x8AB4F8)
    static let logoGoogleDrive = Color(light: 0x188038, dark: 0x81C995)
    static let logoREDCap = Color(light: 0xB1040E, dark: 0xF28B82)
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
    static let listMarkerNSColor = textSecondaryNSColor
    /// `inlineCodeBackground`.
    static let inlineCodeBackgroundNSColor = NSColor.stanfordScaling(.labelColor, alpha: 0.065)

    // MARK: Words of a code file
    //
    // The system's orange is 2.2:1 on white and its green 2.2:1. Each of these
    // clears 4.5:1 on a page and on the shelf, in both modes (ThemeTests).
    static let codeKeywordNSColor = NSColor.stanford(light: skyLightHex, dark: 0x5CB8E8)
    static let codeStringNSColor = NSColor.stanford(light: 0x1F7A3D, dark: 0x81C995)
    static let codeNumberNSColor = NSColor.stanford(light: poppyLightHex, dark: 0xFFA84D)
    static let codeLiteralNSColor = NSColor.stanford(light: 0x7A2E8E, dark: 0xCE93D8)
    static let codeValueNSColor = NSColor.stanford(light: 0xB83A5E, dark: 0xF28BA8)
    static let codeCommentNSColor = textSecondaryNSColor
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
        let shape = RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)

        configuration.label
            .font(Stanford.ui(14, weight: .semibold))
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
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
        return isPrimary ? color : .clear
    }

    private var foregroundColor: Color {
        if !isEnabled {
            return Stanford.coolGrey.opacity(0.82)
        }
        guard isPrimary else { return Stanford.black }
        // The accent is light in dark mode.
        return color == Stanford.interactive ? Stanford.workspaceTileText : .white
    }

    private var strokeColor: Color {
        if !isEnabled {
            return Stanford.borderSubtle
        }
        return isPrimary ? color.opacity(0) : Color.primary.opacity(Stanford.strokeActive)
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
