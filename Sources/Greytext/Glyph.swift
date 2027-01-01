import AppKit

/// The menu-bar icon: a text caret that fills as Greytext learns, fades where
/// it is not reading, and is struck through while macOS protects the keyboard.
struct GlyphState: Equatable {
    var warmth = 0          // 0...10
    var asleep = false      // the app in front is excluded
    var secure = false
    var paused = false
    var needsAttention = false
    var listening = false

    static func warmth(bytes: Int) -> Int {
        guard bytes > 0 else { return 0 }
        return min(10, max(1, Int((10 * log(1 + Double(bytes) / 1_000) / log(301)).rounded())))
    }

    var description: String {
        if needsAttention { return "Greytext: needs attention" }
        if paused { return "Greytext: paused" }
        if secure { return "Greytext: keyboard is protected, not reading" }
        if asleep { return "Greytext: not reading this app" }
        if listening { return "Greytext: learning dictated text" }
        return warmth < 5 ? "Greytext: still learning" : "Greytext: ready"
    }

    func image() -> NSImage {
        let size = NSSize(width: 18, height: 18), s = self
        let image = NSImage(size: size, flipped: false) { _ in
            let caret = NSBezierPath()
            let left: CGFloat = 5.5, right: CGFloat = 12.5, stem: CGFloat = 2.6
            caret.appendRoundedRect(NSRect(x: left, y: 1.5, width: right - left, height: 2), xRadius: 1, yRadius: 1)
            caret.appendRoundedRect(NSRect(x: left, y: 14.5, width: right - left, height: 2), xRadius: 1, yRadius: 1)
            caret.appendRect(NSRect(x: 9 - stem / 2, y: 2.5, width: stem, height: 13))
            let strength: CGFloat = s.asleep || s.secure || s.paused ? 0.4 : 1
            NSColor.black.withAlphaComponent(0.38 * strength).setFill()
            caret.fill()
            NSGraphicsContext.saveGraphicsState()
            NSRect(x: 0, y: 1.5, width: 18, height: 15 * CGFloat(s.warmth) / 10).clip()
            NSColor.black.withAlphaComponent(strength).setFill()
            caret.fill()
            NSGraphicsContext.restoreGraphicsState()
            NSColor.black.setFill(); NSColor.black.setStroke()
            if s.secure {
                let strike = NSBezierPath()
                strike.move(to: NSPoint(x: 2.5, y: 3.5)); strike.line(to: NSPoint(x: 15.5, y: 14.5))
                strike.lineWidth = 1.4; strike.lineCapStyle = .round; strike.stroke()
            } else if s.paused {
                NSBezierPath(rect: NSRect(x: 14, y: 2, width: 1.4, height: 5)).fill()
                NSBezierPath(rect: NSRect(x: 16.3, y: 2, width: 1.4, height: 5)).fill()
            } else if s.needsAttention {
                NSBezierPath(ovalIn: NSRect(x: 13.5, y: 12, width: 4, height: 4)).fill()
            } else if s.listening {
                for (x, h) in [(2.0, 4.0), (15.0, 4.0), (0.2, 2.0), (16.8, 2.0)] {
                    NSBezierPath(rect: NSRect(x: x, y: 9 - h / 2, width: 1.1, height: h)).fill()
                }
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = description
        return image
    }
}
