import Testing
import Foundation
import SwiftUI
import AppKit
@testable import ASTRA

/// Lock in the dark-mode story. Without these tests it's trivially easy
/// to quietly regress a brand color back to a fixed-hex value that
/// disappears on a dark background. Each test resolves the `Color`
/// through `NSColor` against both appearances and asserts the two
/// readings actually differ.
@Suite("StanfordTheme dark-mode")
struct ThemeTests {

    /// Pulls the sRGB components out of a `SwiftUI.Color` by rendering
    /// it through `NSColor` under the given appearance. Returns `nil`
    /// only if the color genuinely fails to resolve.
    private func resolve(_ color: Color, appearance: NSAppearance.Name) -> (r: CGFloat, g: CGFloat, b: CGFloat)? {
        let ns = NSColor(color)
        let app = NSAppearance(named: appearance)
        var comp: (r: CGFloat, g: CGFloat, b: CGFloat)?
        app?.performAsCurrentDrawingAppearance {
            if let srgb = ns.usingColorSpace(.sRGB) {
                comp = (srgb.redComponent, srgb.greenComponent, srgb.blueComponent)
            }
        }
        return comp
    }

    private func approximatelyEqual(
        _ a: (r: CGFloat, g: CGFloat, b: CGFloat),
        _ b: (r: CGFloat, g: CGFloat, b: CGFloat),
        tolerance: CGFloat = 0.01
    ) -> Bool {
        abs(a.r - b.r) < tolerance
            && abs(a.g - b.g) < tolerance
            && abs(a.b - b.b) < tolerance
    }

    private func relativeLuminance(hex: UInt) -> Double {
        func channel(_ shift: UInt) -> Double {
            let srgb = Double((hex >> shift) & 0xFF) / 255.0
            return srgb <= 0.03928
                ? srgb / 12.92
                : pow((srgb + 0.055) / 1.055, 2.4)
        }

        return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
    }

    private func contrastRatio(_ foreground: UInt, _ background: UInt) -> Double {
        let first = relativeLuminance(hex: foreground)
        let second = relativeLuminance(hex: background)
        let lighter = max(first, second)
        let darker = min(first, second)
        return (lighter + 0.05) / (darker + 0.05)
    }

    @Test("Brand colors resolve to different values in light vs dark")
    func brandColorsAreDarkModeAware() {
        let brandColors: [(String, Color)] = [
            ("cardinalRed",    Stanford.cardinalRed),
            ("paloAltoGreen",  Stanford.paloAltoGreen),
            ("lagunita",       Stanford.lagunita),
            ("poppy",          Stanford.poppy),
            ("illuminating",   Stanford.illuminating),
            ("plum",           Stanford.plum),
            ("sky",            Stanford.sky),
            ("bay",            Stanford.bay),
            ("sandstone",      Stanford.sandstone),
            ("stone",          Stanford.stone),
            ("driftwood",      Stanford.driftwood)
        ]
        for (name, color) in brandColors {
            guard
                let light = resolve(color, appearance: .aqua),
                let dark  = resolve(color, appearance: .darkAqua)
            else {
                Issue.record("Failed to resolve \(name)")
                continue
            }
            #expect(
                !approximatelyEqual(light, dark),
                "\(name) renders identically in light and dark; dark variant is missing"
            )
        }
    }

    @Test("Cardinal red light hex is the official Stanford cardinal 0x8C1515")
    func cardinalRedLightPinned() {
        guard let light = resolve(Stanford.cardinalRed, appearance: .aqua) else {
            Issue.record("Could not resolve cardinalRed")
            return
        }
        let expected: (CGFloat, CGFloat, CGFloat) = (0x8C / 255, 0x15 / 255, 0x15 / 255)
        #expect(approximatelyEqual(light, expected))
    }

    @Test("Semantic status aliases point at semantic tokens")
    func semanticStatusAliasesAreBranded() {
        // Status aliases should resolve to their explicit semantic tokens.
        // Error intentionally diverges from Cardinal Red so brand and failure
        // states do not collide.
        let pairs: [(String, Color, Color)] = [
            ("statusHealthy", Stanford.statusHealthy, Stanford.paloAltoGreen),
            ("statusWarn",    Stanford.statusWarn,    Stanford.poppy),
            ("statusError",   Stanford.statusError,   Stanford.errorRed),
            ("statusInfo",    Stanford.statusInfo,    Stanford.sky)
        ]
        for (name, alias, base) in pairs {
            for appearance: NSAppearance.Name in [.aqua, .darkAqua] {
                guard
                    let a = resolve(alias, appearance: appearance),
                    let b = resolve(base, appearance: appearance)
                else {
                    Issue.record("Could not resolve \(name)")
                    continue
                }
                #expect(
                    approximatelyEqual(a, b),
                    "\(name) does not match its underlying brand in \(appearance)"
                )
            }
        }
    }

    @Test("Chat reading text meets paragraph contrast targets")
    func chatReadingTextMeetsContrastTargets() {
        // Dark mode is checked against the real content surface
        // (warmCanvasDarkHex ≈ textBackgroundColor / cardBackground, where
        // reading text sits), not pure black — black is misleadingly lenient
        // for light-on-dark text.
        #expect(contrastRatio(Stanford.readingTextLightHex, 0xFFFFFF) >= 4.5)
        #expect(contrastRatio(Stanford.readingTextLightHex, Stanford.warmCanvasLightHex) >= 4.5)
        #expect(contrastRatio(Stanford.readingTextDarkHex, Stanford.warmCanvasDarkHex) >= 4.5)
    }

    @Test("Low-emphasis text tokens clear WCAG AA (4.5:1) in both modes")
    func secondaryTextMeetsContrastTargets() {
        // Both tokens back small (10–12pt) normal-weight text, so both must
        // clear AA (4.5:1) — there's no large-text 3:1 exemption here. Dark
        // mode is checked against the representative dark content surface
        // (warmCanvasDarkHex), NOT pure black: light-on-dark text has its
        // LOWEST contrast on the lightest real surface, so black would be a
        // misleadingly lenient reference.
        #expect(contrastRatio(Stanford.textSecondaryLightHex, 0xFFFFFF) >= 4.5)
        #expect(contrastRatio(Stanford.textSecondaryLightHex, Stanford.warmCanvasLightHex) >= 4.5)
        #expect(contrastRatio(Stanford.textSecondaryDarkHex, Stanford.warmCanvasDarkHex) >= 4.5)

        #expect(contrastRatio(Stanford.textTertiaryLightHex, 0xFFFFFF) >= 4.5)
        #expect(contrastRatio(Stanford.textTertiaryLightHex, Stanford.warmCanvasLightHex) >= 4.5)
        #expect(contrastRatio(Stanford.textTertiaryDarkHex, Stanford.warmCanvasDarkHex) >= 4.5)
    }

    @Test("The interaction accent is one hue (interactive == focusRing == link == workspaceAccent)")
    func interactionAccentIsUnified() {
        // A0/A2: the scene-level tint and every interactive control should
        // resolve to a single accent. cardinalRed is reserved for the brand
        // mark and errors, so it must NOT be the interaction accent.
        for appearance: NSAppearance.Name in [.aqua, .darkAqua] {
            guard
                let interactive = resolve(Stanford.interactive, appearance: appearance),
                let focusRing = resolve(Stanford.focusRing, appearance: appearance),
                let link = resolve(Stanford.link, appearance: appearance),
                let accent = resolve(Stanford.workspaceAccent, appearance: appearance),
                let cardinal = resolve(Stanford.cardinalRed, appearance: appearance)
            else {
                Issue.record("Could not resolve accent tokens in \(appearance)")
                continue
            }
            #expect(approximatelyEqual(interactive, focusRing), "interactive != focusRing in \(appearance)")
            #expect(approximatelyEqual(interactive, link), "interactive != link in \(appearance)")
            #expect(approximatelyEqual(interactive, accent), "interactive != workspaceAccent in \(appearance)")
            #expect(!approximatelyEqual(interactive, cardinal), "interactive must not be cardinalRed in \(appearance)")
        }
    }

    @Test("Composer surface is a translucent white lift in both modes")
    func composerSurfaceLiftsAboveTheCanvas() {
        // An opaque `cardBackground` fill was a white slab on the light canvas
        // and a dark hole on the dark one. The composer must stay a white wash
        // (lighter than whatever canvas sits behind it) that never goes opaque.
        let expected: [(Color, NSAppearance.Name, CGFloat)] = [
            (Stanford.composerSurface, .aqua, 0.5),
            (Stanford.composerSurface, .darkAqua, 0.05),
            (Stanford.composerSurfaceFocused, .aqua, 0.7),
            (Stanford.composerSurfaceFocused, .darkAqua, 0.07)
        ]
        for (color, appearance, alpha) in expected {
            var resolved: NSColor?
            NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance {
                resolved = NSColor(color).usingColorSpace(.sRGB)
            }
            guard let resolved else {
                Issue.record("Could not resolve composer surface in \(appearance)")
                continue
            }
            #expect(approximatelyEqual((resolved.redComponent, resolved.greenComponent, resolved.blueComponent), (1, 1, 1)))
            #expect(abs(resolved.alphaComponent - alpha) < 0.01, "composer alpha in \(appearance) is \(resolved.alphaComponent)")
        }
    }

    /// The sRGB hex and alpha a token resolves to under `appearance`.
    private func resolvedHexAndAlpha(_ color: Color, _ appearance: NSAppearance.Name) -> (hex: UInt, alpha: CGFloat)? {
        var result: (UInt, CGFloat)?
        NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance {
            guard let c = NSColor(color).usingColorSpace(.sRGB) else { return }
            func byte(_ v: CGFloat) -> UInt { UInt((v * 255).rounded()) }
            result = ((byte(c.redComponent) << 16) | (byte(c.greenComponent) << 8) | byte(c.blueComponent), c.alphaComponent)
        }
        return result
    }

    @Test("Canvas, workspace bar and card surfaces are fixed opaque colors, not system-painted")
    func canvasAndBarAreFixedSurfaces() {
        // `windowBackgroundColor` is wallpaper-tinted and the vibrancy of a system sidebar
        // samples what is behind the window, so the same build drew a #282828, #3A3A3A or
        // #414141 dark canvas. These tokens must resolve to one value per appearance.
        let expected: [(String, Color, NSAppearance.Name, UInt)] = [
            ("canvas", Stanford.canvasBackground, .aqua, Stanford.canvasBackgroundLightHex),
            ("canvas", Stanford.canvasBackground, .darkAqua, Stanford.canvasBackgroundDarkHex),
            // A window that opens over a page is as white as the page.
            ("panel", Stanford.panelBackground, .aqua, Stanford.workspaceContentLightHex),
            ("panel", Stanford.panelBackground, .darkAqua, Stanford.workspaceContentDarkHex),
            // The bar is the same color in both appearances.
            ("bar", Stanford.workspaceBarBackground, .aqua, Stanford.workspaceFrameHex),
            ("bar", Stanford.workspaceBarBackground, .darkAqua, Stanford.workspaceFrameHex),
            ("card", Stanford.cardBackground, .aqua, Stanford.cardBackgroundLightHex),
            ("card", Stanford.cardBackground, .darkAqua, Stanford.cardBackgroundDarkHex),
            // White on a white page would not be seen.
            ("fog", Stanford.fog, .aqua, Stanford.workspaceShelfLightHex),
            ("fog", Stanford.fog, .darkAqua, Stanford.cardBackgroundDarkHex)
        ]
        for (name, color, appearance, hex) in expected {
            guard let resolved = resolvedHexAndAlpha(color, appearance) else {
                Issue.record("Could not resolve \(name) in \(appearance)")
                continue
            }
            #expect(resolved.hex == hex, "\(name) in \(appearance) is #\(String(resolved.hex, radix: 16, uppercase: true))")
            #expect(resolved.alpha == 1, "\(name) in \(appearance) must be opaque")
        }
    }

    @Test("The green frame carries white text, and its accent reads on the sheet and the shelf")
    func workspaceFrameContrast() {
        #expect(contrastRatio(0xFFFFFF, Stanford.workspaceFrameHex) >= 7)
        #expect(contrastRatio(0xFFFFFF, Stanford.workspaceFrameCountHex) >= 4.5)
        #expect(contrastRatio(Stanford.workspaceAccentLightHex, Stanford.workspaceShelfLightHex) >= 4.5)
        #expect(contrastRatio(Stanford.workspaceAccentDarkHex, Stanford.workspaceContentDarkHex) >= 4.5)
        #expect(contrastRatio(0xFFFFFF, Stanford.workspaceAccentLightHex) >= 4.5)
        #expect(contrastRatio(0x000000, Stanford.workspaceAccentDarkHex) >= 4.5)
    }

    @Test("Secondary and tertiary text clear AA on the canvas and card surfaces")
    func textClearsAAOnChromeSurfaces() {
        // The tokens were tuned on the card surface; the canvas is fixed too, so
        // the same 4.5:1 floor is pinned against it.
        let surfaces: [(String, UInt, UInt)] = [
            ("canvas", Stanford.canvasBackgroundLightHex, Stanford.canvasBackgroundDarkHex),
            ("card", Stanford.cardBackgroundLightHex, Stanford.cardBackgroundDarkHex),
            ("workspace sheet", Stanford.workspaceContentLightHex, Stanford.workspaceContentDarkHex),
            ("workspace shelf", Stanford.workspaceShelfLightHex, Stanford.workspaceShelfDarkHex)
        ]
        for (name, light, dark) in surfaces {
            #expect(contrastRatio(Stanford.readingTextLightHex, light) >= 4.5, "reading text on light \(name)")
            #expect(contrastRatio(Stanford.readingTextDarkHex, dark) >= 4.5, "reading text on dark \(name)")
            #expect(contrastRatio(Stanford.textSecondaryLightHex, light) >= 4.5, "secondary on light \(name)")
            #expect(contrastRatio(Stanford.textSecondaryDarkHex, dark) >= 4.5, "secondary on dark \(name)")
            #expect(contrastRatio(Stanford.textTertiaryLightHex, light) >= 4.5, "tertiary on light \(name)")
            #expect(contrastRatio(Stanford.textTertiaryDarkHex, dark) >= 4.5, "tertiary on dark \(name)")
        }
    }

    @Test("Orange and blue words read on the page and the shelf, and white words on them")
    func orangeAndBlueClearAA() {
        // The brand's poppy (#E98300) is 2.7:1 on white, and its sky (#0098DB) 3.2:1.
        for hex in [Stanford.poppyLightHex, Stanford.skyLightHex] {
            #expect(contrastRatio(hex, Stanford.workspaceContentLightHex) >= 4.5)
            #expect(contrastRatio(hex, Stanford.workspaceShelfLightHex) >= 4.5)
        }
    }

    @Test("Words on a fill read in both appearances")
    func wordsOnAFillClearAA() throws {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let words = try #require(resolvedHexAndAlpha(Stanford.workspaceTileText, appearance)).hex
            let fills = [
                ("accent", Stanford.interactive), ("healthy", Stanford.statusHealthy), ("warn", Stanford.statusWarn),
                ("error", Stanford.statusError), ("gray", Stanford.coolGrey)
            ]
            for (name, fill) in fills {
                let hex = try #require(resolvedHexAndAlpha(fill, appearance)).hex
                #expect(contrastRatio(words, hex) >= 4.5, "\(name) in \(appearance.rawValue)")
            }
            for (name, fill) in [("stop", Stanford.cardinalRed), ("delete", Stanford.destructiveFill)] {
                let hex = try #require(resolvedHexAndAlpha(fill, appearance)).hex
                #expect(contrastRatio(0xFFFFFF, hex) >= 4.5, "white on \(name) in \(appearance.rawValue)")
            }
        }
    }

    @Test("White words stand only on a fill that is dark in both appearances")
    func whiteWordsStandOnDarkFills() throws {
        // The accent and the colors of a state are light in dark mode. Their words
        // take `workspaceTileText`. These three stand on the frame or on a deep red.
        let onDark = ["WorkspaceHeaderControls.swift", "WorkspaceArchiveSheet.swift", "ComposerToolbar.swift"]
        let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Astra/Views")
        let files = try #require(FileManager.default.enumerator(at: views, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
        #expect(files.count > 100)
        let white = try files
            .filter { try String(contentsOf: $0, encoding: .utf8).contains(".foregroundStyle(.white)") }
            .map(\.lastPathComponent)
        #expect(Set(white).isSubset(of: onDark), "Use Stanford.workspaceTileText: \(white)")
    }

    @Test("The words of a code file clear AA on a page and on the shelf")
    func codeWordsClearAA() throws {
        let words = [
            Stanford.codeKeywordNSColor, Stanford.codeStringNSColor, Stanford.codeNumberNSColor,
            Stanford.codeLiteralNSColor, Stanford.codeValueNSColor, Stanford.codeCommentNSColor
        ].map(Color.init(nsColor:))
        for word in words {
            let light = try #require(resolvedHexAndAlpha(word, .aqua)).hex
            let dark = try #require(resolvedHexAndAlpha(word, .darkAqua)).hex
            for surface in [Stanford.workspaceContentLightHex, Stanford.workspaceShelfLightHex] {
                #expect(contrastRatio(light, surface) >= 4.5, "#\(String(light, radix: 16))")
            }
            for surface in [Stanford.workspaceContentDarkHex, Stanford.workspaceShelfDarkHex] {
                #expect(contrastRatio(dark, surface) >= 4.5, "#\(String(dark, radix: 16))")
            }
        }
    }

    @Test("Every symbol named in the code exists, so no icon is an empty space")
    func namedSymbolsExist() throws {
        // The value may choose between names. One it is compared with is no name.
        let value = try NSRegularExpression(pattern: #"(?:systemName|systemImage|symbolName|icon): ([^,\n]*)"#)
        let name = try NSRegularExpression(pattern: #"(?<!== )"([a-z0-9]+(?:\.[a-z0-9]+)*)""#)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let files = FileManager.default.enumerator(at: root.appendingPathComponent("Astra"), includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        var names: Set<String> = [
            TaskActivityPresentation(taskID: UUID(), kind: .waitingForResource, request: nil).sidebarSystemImage ?? "none"
        ]
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for match in value.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                for found in name.matches(in: text, range: match.range(at: 1)) {
                    if let range = Range(found.range(at: 1), in: text) { names.insert(String(text[range])) }
                }
            }
        }
        #expect(names.count > 200)
        let missing = names.filter { NSImage(systemSymbolName: $0, accessibilityDescription: nil) == nil }.sorted()
        #expect(missing.isEmpty, "macOS has no symbol with these names: \(missing)")
    }

    @Test("Only documents have serif headings: the app's titles share one letter")
    func onlyDocumentsUseTheSerif() throws {
        let documents: Set<String> = [
            "StanfordTheme.swift", "MarkdownTextView.swift", "MarkdownRenderSegments.swift",
            "WorkspaceContextTextStyle.swift"
        ]
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let files = FileManager.default.enumerator(at: root.appendingPathComponent("Astra"), includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" && !documents.contains($0.lastPathComponent) } ?? []
        #expect(files.count > 100)
        let serif = ["Stanford.heading(", "Stanford.nsHeading(", "Stanford.documentExcerpt(", "design: .serif"]
        let violations = try files.filter { file in
            let text = try String(contentsOf: file, encoding: .utf8)
            return serif.contains { text.contains($0) }
        }.map(\.lastPathComponent)
        #expect(violations.isEmpty, "Use Stanford.pageTitle for a title: \(violations)")
    }

    @Test("Short texts use the app's grays: the system's are too pale on white")
    func viewsDoNotUseTheSystemGrays() throws {
        // `.secondary` is 3.9:1 on white and `.tertiary` 1.8:1. The windows that keep
        // the controls of macOS keep its grays too.
        let native: Set<String> = [
            "SettingsView.swift", "SettingsRuntimeTab.swift", "RuntimeSetupSection.swift",
            "AntigravityADCSetupPanel.swift", "LogViewerView.swift", "UsageDashboardView.swift"
        ]
        let gray = try NSRegularExpression(pattern: #"foregroundStyle\([^)]*(?<![\w.])(Color)?\.(secondary|tertiary)\b(?!\.opacity)|^\s*\.(secondary|tertiary)$"#)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let files = FileManager.default.enumerator(at: root.appendingPathComponent("Astra/Views"), includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" && !native.contains($0.lastPathComponent) } ?? []
        #expect(files.count > 100)
        var violations: [String] = []
        for file in files {
            for (index, line) in try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n").enumerated()
            where gray.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                violations.append("\(file.lastPathComponent):\(index + 1)")
            }
        }
        #expect(violations.isEmpty, "Use Stanford.textSecondary or textTertiary: \(violations)")
    }

    @Test("The text of the workspace bar clears AA on it")
    func barTextClearsAA() throws {
        // The bar is dark in both appearances and shows the dark values of its
        // two text tokens.
        let bar = try #require(resolvedHexAndAlpha(Stanford.workspaceBarBackground, .aqua)).hex
        for text in [Stanford.workspaceFrameText, Stanford.workspaceFrameSecondaryText] {
            #expect(contrastRatio(try #require(resolvedHexAndAlpha(text, .darkAqua)).hex, bar) >= 4.5)
        }
    }

    @Test("Views draw from Stanford tokens, not wallpaper-, OS- or accent-dependent sources")
    func viewsDoNotReadSystemPaintedSurfaces() throws {
        // Each pattern is a way the same build rendered differently per Mac: a tinted or
        // OS-versioned system background, a translucent material, macOS 26 Liquid Glass,
        // or the user's System Settings accent. Surfaces come from `Stanford` tokens and
        // accents from `Stanford.interactive` / `interactiveNSColor`.
        let banned = try NSRegularExpression(pattern: [
            #"\.(windowBackgroundColor|underPageBackgroundColor|textBackgroundColor|controlBackgroundColor)"#,
            #"\.(controlAccentColor|selectedTextBackgroundColor|selectedContentBackgroundColor)"#,
            #"Color\.accentColor"#,
            #"\.(ultraThin|thin|regular|thick|ultraThick)Material\b|\.background\(\.bar\)"#,
            #":\s*Material\b|\bMaterial\s*=|=\s*\.bar\b"#,
            #"glassEffect|GlassEffectContainer|backgroundExtensionEffect|NSVisualEffectView"#
        ].joined(separator: "|"))
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        // `SidebarColumnBacking` looks up the system sidebar material only to cover it.
        let sources = FileManager.default.enumerator(at: root.appendingPathComponent("Astra"), includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" && $0.lastPathComponent != "SidebarColumnBacking.swift" } ?? []
        var violations: [String] = []
        for file in sources {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() {
                let code = line.components(separatedBy: "//").first ?? line
                if banned.firstMatch(in: code, range: NSRange(code.startIndex..., in: code)) != nil {
                    violations.append("\(file.lastPathComponent):\(index + 1)  \(line.trimmingCharacters(in: .whitespaces).prefix(100))")
                }
            }
        }
        #expect(violations.isEmpty, "Use a Stanford surface or accent token:\n\(violations.joined(separator: "\n"))")
    }

    @Test("A menu takes the scheme of the content, inside the dark frame and outside it")
    func menuSchemeFollowsTheContent() {
        for scheme in [ColorScheme.light, .dark] {
            var environment = EnvironmentValues()
            environment.colorScheme = scheme
            #expect(environment.workspaceBarContentScheme == scheme)
            environment.workspaceBarContentScheme = scheme
            environment.colorScheme = .dark // the bar
            #expect(environment.workspaceBarContentScheme == scheme)
        }
    }

    @Test("Workspace navigation names its colors and never mixes its own")
    func navigationColorsComeFromTheTheme() throws {
        // A hex value in a view is a color that a change of the theme misses.
        let raw = #"(Color|NSColor)(\.stanford)?\((light|hex|red|hue|\.sRGB|srgbRed|calibratedRed):?"#
        let named = #"Color\.(red|orange|yellow|green|mint|teal|cyan|blue|indigo|purple|pink)\b"#
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let navigation = root.appendingPathComponent("Astra/Views/Navigation")
        let files = try FileManager.default.contentsOfDirectory(at: navigation, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" } + [root.appendingPathComponent("Astra/Views/Components/MenuStyle.swift")]
        #expect(files.count > 20)
        var violations: [String] = []
        for file in files {
            for (index, line) in try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n").enumerated() {
                let code = line.components(separatedBy: "//").first ?? line
                if code.range(of: "\(raw)|\(named)", options: .regularExpression) != nil {
                    violations.append("\(file.lastPathComponent):\(index + 1)  \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        #expect(violations.isEmpty, "Add the color to StanfordTheme.swift:\n\(violations.joined(separator: "\n"))")
    }

    @Test("Every menu of workspace navigation stands on the menu surface")
    func menusShareOneSurface() throws {
        // A popover without it shows what is behind the window.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let views = root.appendingPathComponent("Astra/Views")
        let files = try FileManager.default.contentsOfDirectory(
            at: views.appendingPathComponent("Navigation"), includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "swift" } + [
            "TaskMainView.swift", "TaskDecisionDockView.swift", "Components/ComposerToolbar.swift",
            "Components/AppMenu.swift"
        ].map(views.appendingPathComponent)
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            let popovers = source.components(separatedBy: ".popover(").count - 1
            let surfaces = source.components(separatedBy: ".menuSurface()").count - 1
            #expect(popovers == surfaces, "\(file.lastPathComponent): \(popovers) popovers, \(surfaces) surfaces")
        }
    }

    @Test("A TextEditor painted with the card token hides its own scroll background")
    func textEditorsHideTheirScrollBackground() throws {
        // TextEditor's scroll view fills with a system color over `.background`, so the token
        // showed only in the padding rim and the editable area stayed OS-dependent.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let sources = FileManager.default.enumerator(at: root.appendingPathComponent("Astra"), includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        var violations: [String] = []
        for file in sources {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() where line.contains("TextEditor(") {
                // The modifier chain runs to the next editor, or 14 lines.
                let rest = lines[(index + 1)..<min(index + 15, lines.count)]
                let chain = rest.prefix { !$0.contains("TextEditor(") }.joined(separator: "\n")
                if chain.contains(".background(Stanford.cardBackground)"), !chain.contains(".scrollContentBackground(.hidden)") {
                    violations.append("\(file.lastPathComponent):\(index + 1)")
                }
            }
        }
        #expect(violations.isEmpty, "Add .scrollContentBackground(.hidden) before the token background:\n\(violations.joined(separator: "\n"))")
    }

    @Test("The interaction accent reaches AppKit text views as the same hue")
    func interactionAccentReachesAppKit() {
        for (appearance, hex) in [(NSAppearance.Name.aqua, Stanford.workspaceAccentLightHex), (.darkAqua, Stanford.workspaceAccentDarkHex)] {
            guard let accent = resolvedHexAndAlpha(Stanford.interactive, appearance) else {
                Issue.record("Could not resolve interactive in \(appearance)")
                continue
            }
            #expect(accent.hex == hex)
            var selection: NSColor?
            NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance {
                selection = (Stanford.textSelectionAttributes[.backgroundColor] as? NSColor)?.usingColorSpace(.sRGB)
            }
            #expect(abs((selection?.alphaComponent ?? 0) - 0.30) < 0.01, "selection is a 30% wash in \(appearance)")
            #expect(Stanford.interactiveNSColor === Stanford.workspaceAccentNSColor)
        }
    }

    @Test("Borders, dividers, and hairlines stay on the stroke scale")
    func bordersStayOnTheStrokeScale() throws {
        // Borders drifted to 12 neutral strengths, a warm sandstone family,
        // and 0.5–3pt widths. Every stroke, restyled divider, and 1pt hairline
        // must now use a Stanford stroke token. Data marks (charts, diagram
        // edges) and the onboarding guidance glow are not borders; knockout
        // rings stroke with `cardBackground` and are skipped by color.
        let exempt: Set<String> = ["StanfordTheme.swift", "WorkspaceAppChartViews.swift", "WorkspaceAppDiagramGraph.swift", "OnboardingWizardChrome.swift"]
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let views = root.appendingPathComponent("Astra")
        let rawOpacity = try NSRegularExpression(pattern: #"\.opacity\([^)]*\b0?\.\d*[1-9]"#)
        let offScaleColor = try NSRegularExpression(pattern: #"sandstone|Color\.secondary|coolGrey"#)
        // Compare the whole literal: `1.5` must not pass as "starts with 1".
        let literalWidth = try NSRegularExpression(pattern: #"lineWidth: (?!1(?![0-9.]))[0-9.]+|\? (?!1(?![0-9.]))[0-9.]+ : 1(?![0-9.])"#)
        var violations: [String] = []
        let files = FileManager.default.enumerator(at: views, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" && !exempt.contains($0.lastPathComponent) } ?? []
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() {
                let window = lines[index..<min(index + 4, lines.count)].joined(separator: " ")
                var checked = ""
                // A width can also live in a reusable `StrokeStyle` declared apart from `.stroke`.
                let strokeCall = #"\.stroke(Border)?\(|StrokeStyle\("#
                if line.range(of: strokeCall, options: .regularExpression) != nil {
                    // Read through the balanced closing parenthesis, however many
                    // lines the arguments span, so a trailing width is not cut off.
                    let call = lines[index..<min(index + 60, lines.count)].joined(separator: " ")
                    if let range = call.range(of: strokeCall, options: .regularExpression),
                       !call[range.upperBound...].hasPrefix("Stanford.cardBackground") {
                        var depth = 0
                        for character in call[range.lowerBound...] {
                            checked.append(character)
                            if character == "(" { depth += 1 }
                            if character == ")" { depth -= 1; if depth == 0 { break } }
                        }
                    }
                } else if let divider = line.range(of: "Divider()"),
                          case let chain = ([String(line[divider.upperBound...])] + lines[(index + 1)...]
                            .prefix { $0.trimmingCharacters(in: .whitespaces).hasPrefix(".") })
                            .map { $0.trimmingCharacters(in: .whitespaces) }.joined(),
                          chain.contains(".opacity(") || chain.contains(".overlay(") {
                    // Scan the whole modifier chain: inline, continuation lines,
                    // and restyles behind another modifier like `.frame(...)`.
                    checked = "restyled Divider(): \(chain)"
                } else if line.contains(".fill("),
                          window.range(of: #"\.fill\([^\n]*\)\s*\.frame\((width|height): 1\)"#, options: .regularExpression) != nil {
                    checked = line
                }
                let range = NSRange(checked.startIndex..., in: checked)
                if checked.hasPrefix("restyled")
                    || rawOpacity.firstMatch(in: checked, range: range) != nil
                    || offScaleColor.firstMatch(in: checked, range: range) != nil
                    || literalWidth.firstMatch(in: checked, range: range) != nil {
                    violations.append("\(file.lastPathComponent):\(index + 1)  \(checked.trimmingCharacters(in: .whitespaces).prefix(120))")
                }
            }
        }
        #expect(violations.isEmpty, "Off-scale borders:\n\(violations.joined(separator: "\n"))")
    }

    @Test("Bundled Stanford typography fonts are packaged")
    func bundledTypographyFontsArePackaged() {
        let filenames = Set(StanfordFontRegistrar.bundledFontURLs().map(\.lastPathComponent))

        #expect(filenames == Set(StanfordFontRegistrar.bundledFontResourceNames))
    }
}

@Suite("AppearancePreference")
struct AppearancePreferenceTests {
    @Test("system maps to nil ColorScheme")
    func systemIsUnmanaged() {
        #expect(AppearancePreference.system.colorScheme == nil)
    }

    @Test("light / dark map to their ColorScheme cases")
    func explicitModesResolve() {
        #expect(AppearancePreference.light.colorScheme == .light)
        #expect(AppearancePreference.dark.colorScheme == .dark)
    }

    @Test("Quick toggle switches away from the currently rendered mode")
    func quickToggleUsesResolvedColorScheme() {
        #expect(AppearancePreference.toggled(from: .light) == .dark)
        #expect(AppearancePreference.toggled(from: .dark) == .light)
    }

    @Test("Raw values round-trip through AppStorage")
    func rawValuesRoundTrip() {
        for p in AppearancePreference.allCases {
            let reconstructed = AppearancePreference(rawValue: p.rawValue)
            #expect(reconstructed == p)
        }
    }

    @Test("Labels and symbols are non-empty")
    func metadataPresent() {
        for p in AppearancePreference.allCases {
            #expect(!p.label.isEmpty)
            #expect(!p.symbolName.isEmpty)
        }
    }
}
