import AppKit

extension NSAttributedString.Key {
    /// A Markdown mark that takes no space and is not drawn. The character
    /// stays in the text.
    static let workspaceContextHidden = NSAttributedString.Key("astra.context.hidden")
    /// A list's "-", "*" or "+", drawn as a bullet.
    static let workspaceContextBullet = NSAttributedString.Key("astra.context.bullet")
    /// What is drawn behind whole lines: a `WorkspaceContextLayoutManager.Block`.
    static let workspaceContextBlock = NSAttributedString.Key("astra.context.block")
    /// Inline code, which has a chip behind it.
    static let workspaceContextChip = NSAttributedString.Key("astra.context.chip")
}

/// Draws the text of the Context page as if it were rendered. TextKit 1,
/// because only its layout manager can leave a character without a glyph:
/// hiding a mark is then an attribute, and the text, its undo steps and what a
/// copy writes stay the exact Markdown.
final class WorkspaceContextLayoutManager: NSLayoutManager, NSLayoutManagerDelegate {
    enum Block: String {
        case code, quote, divider
    }

    private static let blockRadius: CGFloat = 6
    private static let chipRadius: CGFloat = 4

    override init() {
        super.init()
        delegate = self
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        delegate = self
    }

    // MARK: - Glyphs

    func layoutManager(
        _ layoutManager: NSLayoutManager,
        shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>,
        properties: UnsafePointer<NSLayoutManager.GlyphProperty>,
        characterIndexes: UnsafePointer<Int>,
        font: NSFont,
        forGlyphRange glyphRange: NSRange
    ) -> Int {
        guard let storage = textStorage, glyphRange.length > 0 else { return 0 }
        var newGlyphs: [CGGlyph]?
        var newProperties: [NSLayoutManager.GlyphProperty]?
        var run = NSRange(location: NSNotFound, length: 0)
        var isHidden = false
        var isBullet = false
        let whole = NSRange(location: 0, length: storage.length)

        for index in 0..<glyphRange.length {
            let character = characterIndexes[index]
            guard character < whole.length else { continue }
            if !NSLocationInRange(character, run) {
                let attributes = storage.attributes(at: character, effectiveRange: &run)
                isHidden = attributes[.workspaceContextHidden] != nil
                isBullet = attributes[.workspaceContextBullet] != nil
            }
            if isHidden {
                if newProperties == nil {
                    newProperties = Array(UnsafeBufferPointer(start: properties, count: glyphRange.length))
                }
                newProperties?[index] = .null
            } else if isBullet, let bullet = Self.bulletGlyph(in: font) {
                if newGlyphs == nil {
                    newGlyphs = Array(UnsafeBufferPointer(start: glyphs, count: glyphRange.length))
                }
                newGlyphs?[index] = bullet
            }
        }

        guard newGlyphs != nil || newProperties != nil else { return 0 }
        let finalGlyphs = newGlyphs ?? Array(UnsafeBufferPointer(start: glyphs, count: glyphRange.length))
        let finalProperties = newProperties ?? Array(UnsafeBufferPointer(start: properties, count: glyphRange.length))
        setGlyphs(
            finalGlyphs,
            properties: finalProperties,
            characterIndexes: characterIndexes,
            font: font,
            forGlyphRange: glyphRange
        )
        return glyphRange.length
    }

    private static func bulletGlyph(in font: NSFont) -> CGGlyph? {
        var character: UniChar = 0x2022
        var glyph: CGGlyph = 0
        return CTFontGetGlyphsForCharacters(font, &character, &glyph, 1) ? glyph : nil
    }

    /// The line a character is on. TextKit counts a hidden mark at the start
    /// of a line to the line above, so this asks for the first glyph that is
    /// drawn.
    func lineRect(forCharacterAt character: Int) -> NSRect? {
        guard let storage = textStorage else { return nil }
        if character >= storage.length, extraLineFragmentTextContainer != nil { return extraLineFragmentRect }
        guard numberOfGlyphs > 0 else { return nil }
        var glyph = min(glyphIndexForCharacter(at: character), numberOfGlyphs - 1)
        while glyph < numberOfGlyphs - 1, propertyForGlyph(at: glyph).contains(.null) { glyph += 1 }
        return lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
    }

    // MARK: - Backgrounds

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        if let storage = textStorage, glyphsToShow.length > 0 {
            let characters = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
            drawBlocks(in: characters, of: storage, at: origin)
            drawChips(in: characters, of: storage, at: origin)
        }
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
    }

    private func drawBlocks(in characters: NSRange, of storage: NSTextStorage, at origin: NSPoint) {
        let whole = NSRange(location: 0, length: storage.length)
        var position = characters.location
        while position < NSMaxRange(characters) {
            var run = NSRange()
            // The whole block, not only the part to redraw: its corners are
            // round, and they must not move while the page scrolls.
            let value = storage.attribute(.workspaceContextBlock, at: position, longestEffectiveRange: &run, in: whole)
            if let name = value as? String, let block = Block(rawValue: name) {
                draw(block, over: run, at: origin)
            }
            position = NSMaxRange(run)
        }
    }

    private func draw(_ block: Block, over characters: NSRange, at origin: NSPoint) {
        guard let container = textContainers.first,
              let first = lineRect(forCharacterAt: characters.location),
              let last = lineRect(forCharacterAt: NSMaxRange(characters) - 1) else { return }
        let area = NSRect(
            x: origin.x, y: origin.y + first.minY,
            width: container.size.width, height: last.maxY - first.minY
        )
        switch block {
        case .code:
            NSColor.labelColor.withAlphaComponent(0.05).setFill()
            NSBezierPath(roundedRect: area, xRadius: Self.blockRadius, yRadius: Self.blockRadius).fill()
        case .quote:
            NSColor.tertiaryLabelColor.setFill()
            NSBezierPath(
                roundedRect: NSRect(x: area.minX, y: area.minY, width: 3, height: area.height),
                xRadius: 1.5, yRadius: 1.5
            ).fill()
        case .divider:
            NSColor.separatorColor.setFill()
            NSRect(x: area.minX, y: area.midY.rounded(), width: area.width, height: 1).fill(using: .sourceOver)
        }
    }

    private func drawChips(in characters: NSRange, of storage: NSTextStorage, at origin: NSPoint) {
        guard let container = textContainers.first else { return }
        storage.enumerateAttribute(.workspaceContextChip, in: characters) { value, run, _ in
            guard value != nil else { return }
            let glyphs = glyphRange(forCharacterRange: run, actualCharacterRange: nil)
            guard glyphs.length > 0,
                  let font = storage.attribute(.font, at: run.location, effectiveRange: nil) as? NSFont else { return }
            Stanford.inlineCodeBackgroundNSColor.setFill()
            enumerateLineFragments(forGlyphRange: glyphs) { fragment, _, _, fragmentGlyphs, _ in
                let part = NSIntersectionRange(fragmentGlyphs, glyphs)
                guard part.length > 0 else { return }
                let bounds = self.boundingRect(forGlyphRange: part, in: container)
                // The line is taller than its letters; the chip is not.
                let baseline = fragment.minY + self.location(forGlyphAt: part.location).y
                let chip = NSRect(
                    x: origin.x + bounds.minX - 2, y: origin.y + baseline - font.ascender - 1,
                    width: bounds.width + 4, height: font.ascender - font.descender + 2
                )
                NSBezierPath(roundedRect: chip, xRadius: Self.chipRadius, yRadius: Self.chipRadius).fill()
            }
        }
    }
}
