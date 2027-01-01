import AppKit
import CoreText
import GhostCore
import SwiftUI

/// A label cell adds a horizontal inset and rounds the line box independently
/// of the editor. Draw the shaped glyphs at a specified baseline instead.
private final class InkView: NSView {
    var line: CTLine?
    var origin = CGPoint.zero
    var underline: Range<CGFloat> = 0..<0
    var underlineY: CGFloat = 0

    override func draw(_ dirtyRect: NSRect) {
        guard let line, let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.textMatrix = .identity
        ctx.textPosition = origin
        CTLineDraw(line, ctx)
        if !underline.isEmpty {
            ctx.setLineWidth(1)
            ctx.setLineCap(.round)
            ctx.setLineDash(phase: 0, lengths: [0.1, 2.4])
            ctx.setStrokeColor(NSColor(white: 0.56, alpha: 0.9).cgColor)
            ctx.move(to: CGPoint(x: origin.x + underline.lowerBound, y: underlineY))
            ctx.addLine(to: CGPoint(x: origin.x + underline.upperBound, y: underlineY))
            ctx.strokePath()
        }
    }
}

/// The grey suggestion: a borderless, click-through panel drawn at the caret.
/// It never takes focus and never intercepts the mouse.
final class OverlayWindow {
    private let panel = OverlayWindow.makePanel()
    private let inkView = InkView()
    private var anchor = CGPoint.zero     // unsnapped, so advances never accumulate rounding error
    private var scale: CGFloat = 1
    private var tracking: CGFloat = 0
    private var displayed: Suggestion?
    private let whisper = OverlayWindow.makePanel()
    private var font = NSFont.systemFont(ofSize: 13)
    private(set) var isVisible = false
    var whisperVisible: Bool { whisper.isVisible }

    private static func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.animationBehavior = .none        // macOS would fade old text out over the new
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        return panel
    }

    init() {
        panel.contentView = inkView
        whisper.hasShadow = true
    }

    /// Ink follows confidence: solid where the model is sure, thin where it is
    /// guessing. The dotted underline marks what the next Tab takes.
    static func ink(_ s: Suggestion, font: NSFont, tracking: CGFloat = 0) -> NSAttributedString {
        let out = NSMutableAttributedString(string: s.text, attributes: [.font: font])
        if tracking != 0 { out.addAttribute(.kern, value: tracking, range: NSRange(location: 0, length: out.length)) }
        var at = 0
        for (i, ch) in s.text.enumerated() {
            let p = i < s.probs.count ? s.probs[i] : 1
            let alpha = min(1, max(0.5, 0.4 + 0.65 * p))
            let length = ch.utf16.count
            out.addAttribute(.foregroundColor, value: NSColor(white: 0.56, alpha: alpha),
                             range: NSRange(location: at, length: length))
            at += length
        }
        return out
    }

    func show(_ s: Suggestion, at caret: NSRect, font hostFont: NSFont? = nil, tracking: CGFloat = 0) {
        let target = hostFont ?? CaretGeometry.fallbackFont(height: caret.height)
        let next = CGPoint(x: caret.minX, y: CaretGeometry.baseline(caret: caret, font: target))
        let screen = NSScreen.screens.first { $0.frame.contains(next) } ?? NSScreen.main
        let backing = screen?.backingScaleFactor ?? 1
        guard !isVisible || displayed != s || target != font || next != anchor || backing != scale || tracking != self.tracking else { return }
        anchor = next
        scale = backing
        self.tracking = tracking
        font = target
        draw(s)
    }

    private func draw(_ s: Suggestion) {
        let line = CTLineCreateWithAttributedString(Self.ink(s, font: font, tracking: tracking))
        var ascent: CGFloat = 0, descent: CGFloat = 0
        let width = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
        let first = WordStep.next(s.text)
        let start = CTLineGetOffsetForStringIndex(line, first.prefix(while: \.isWhitespace).utf16.count, nil)
        let end = CTLineGetOffsetForStringIndex(line, first.utf16.count, nil)
        // NSWindow rounds origins to whole points, even at 2x. Keep the
        // remaining fraction in the view and snap the *ink* to backing pixels.
        let x = CaretGeometry.pixel(anchor.x, scale: scale)
        let y = CaretGeometry.pixel(anchor.y, scale: scale)
        let underline = min(-2, font.underlinePosition)
        let frame = CGRect(x: floor(x) - 2, y: floor(y - max(descent, -underline)) - 2,
                           width: ceil(width) + 6, height: ceil(ascent + max(descent, -underline)) + 6)
        inkView.line = line
        inkView.origin = CGPoint(x: x - frame.minX, y: y - frame.minY)
        inkView.underline = start..<max(start, end)
        inkView.underlineY = CaretGeometry.pixel(inkView.origin.y + underline, scale: scale)
        inkView.needsDisplay = true
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        if !isVisible { panel.orderFrontRegardless(); isVisible = true }
        displayed = s
    }

    /// The offset in the shaped line includes kerning and leading spaces. A
    /// fresh AX position replaces this estimate as soon as the edit arrives.
    func advance(past taken: String, showing rest: Suggestion) {
        hideWhisper()
        guard let line = inkView.line else { return }
        anchor.x += CTLineGetOffsetForStringIndex(line, taken.utf16.count, nil)
        draw(rest)
    }

    func hide() {
        hideWhisper()
        if isVisible { panel.orderOut(nil); isVisible = false }
        displayed = nil
        inkView.line = nil
    }

    func showWhisper(_ view: WhisperView) {
        guard isVisible else { return }
        let host = NSHostingView(rootView: view)
        let size = host.fittingSize
        whisper.contentView = host
        let anchor = panel.frame
        let screen = (NSScreen.screens.first { $0.frame.contains(anchor.origin) } ?? NSScreen.main)?.visibleFrame ?? .zero
        var origin = NSPoint(x: anchor.minX - 8, y: anchor.minY - size.height - 6)
        if origin.y < screen.minY { origin.y = anchor.maxY + 6 }
        origin.x = max(screen.minX + 6, min(origin.x, screen.maxX - size.width - 6))
        whisper.setFrame(NSRect(origin: origin, size: size), display: true)
        whisper.orderFrontRegardless()
    }

    func hideWhisper() { if whisper.isVisible { whisper.orderOut(nil) } }
}

/// Held ⌥: why this suggestion is here.
struct WhisperView: View {
    let info: Corpus.Provenance
    let appName: String?
    let hereName: String
    let confidence: Double

    private var headline: String {
        info.count == 0 ? "No exact match in history" : "Seen in history \(info.count.formatted())×"
    }
    private var source: (String, String) {
        switch info.source {
        case .app: return ("circle.fill", hereName)
        case .allApps: return ("circle.dotted", "all apps")
        case .model: return ("diamond", "general English")
        }
    }
    private var detail: String {
        var parts: [String] = []
        if let last = info.last { parts.append("Last \(Date(timeIntervalSince1970: last).formatted(.relative(presentation: .named)))") }
        if let appName, appName != hereName { parts.append("mostly in \(appName)") }
        parts.append("\(Int((confidence * 100).rounded()))% sure")
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(headline).font(.system(size: 12, weight: .semibold)).fixedSize()
                Spacer(minLength: 8)
                Label(source.1, systemImage: source.0).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
            }
            Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
            VStack(spacing: 4) {
                ForEach(info.ladder, id: \.length) { rung in
                    HStack(spacing: 8) {
                        Text("\(rung.length) letters").frame(width: 58, alignment: .leading)
                        GeometryReader { g in
                            Capsule().fill(.quaternary)
                            Capsule().fill(Color.accentColor).frame(width: g.size.width * rung.purity)
                        }.frame(height: 5)
                        Text(rung.count == 0 ? "–" : "\(rung.count)\(rung.capped ? "+" : "")").frame(width: 30, alignment: .trailing)
                    }
                    .font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
                    .opacity(rung.count == 0 ? 0.45 : 1)
                }
            }
            Text("⌫ never suggest this   ↩ open in N-grams").font(.system(size: 10)).foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(width: 290)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
    }
}
