import AppKit

enum CaretGeometry {
    /// AX coordinates have a top-left origin. TextKit can return an empty-range
    /// box one line *above* the last glyph. A wrapped caret is below it instead.
    static func bounds(insertion: CGRect?, previousGlyph: CGRect?) -> CGRect? {
        let insertion = insertion.flatMap { usable($0) && $0.width < 4 ? $0 : nil }
        if let g = previousGlyph, usable(g), g.width <= g.height * 2,
           insertion.map({ $0.minY < g.minY - 2 }) ?? true {
            return CGRect(x: g.maxX, y: g.minY, width: 0, height: g.height)
        }
        // A collapsed caret may still be one pixel wide. Ink starts at its
        // origin, not after that pixel. Only a preceding glyph uses maxX.
        return insertion
    }

    private static func usable(_ r: CGRect) -> Bool {
        r.minX.isFinite && r.maxX.isFinite && r.minY.isFinite && r.maxY.isFinite &&
        r.size.width >= 0 && (2...256).contains(r.size.height)
    }

    private static let layout = NSLayoutManager()

    /// TextKit's baseline is font specific (and isn't always the ascender).
    /// Center only the host's additional line spacing, not a padded label.
    static func baseline(caret: CGRect, font: NSFont) -> CGFloat {
        let height = layout.defaultLineHeight(for: font)
        let leading = (caret.height - height) / 2
        let extra = abs(leading) < 0.5 ? 0 : leading
        return caret.maxY - layout.defaultBaselineOffset(for: font) - extra
    }

    static func pixel(_ value: CGFloat, scale: CGFloat) -> CGFloat {
        (value * scale).rounded() / scale
    }

    static func fallbackFont(height: CGFloat) -> NSFont {
        // Match the system font's actual line height, including its rounding.
        let guess = min(60, max(8, (height / 1.18).rounded()))
        let candidates = [guess, guess - 1, guess + 1].map { NSFont.systemFont(ofSize: $0) }
        return candidates.min { abs(layout.defaultLineHeight(for: $0) - height) < abs(layout.defaultLineHeight(for: $1) - height) }!
    }
}
