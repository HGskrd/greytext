import AppKit

/// One focused field. Stores geometry and fit errors only, never editor text.
struct EditorMetrics {
    private static let inter: CTFontDescriptor? = {
        guard let url = Bundle.module.url(forResource: "Inter-Regular", withExtension: "woff2", subdirectory: "Fonts"),
              let data = try? Data(contentsOf: url) else { return nil }
        return (CTFontManagerCreateFontDescriptorsFromData(data as CFData) as? [CTFontDescriptor])?.first
    }()

    private struct Fit {
        let font: NSFont
        var distance: CGFloat = 0
        var error: CGFloat = 0
        var discrepancy: CGFloat = 0

        func width(of run: String) -> CGFloat {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: run, attributes: [.font: font]))
            return CTLineGetTypographicBounds(line, nil, nil, nil)
        }

        mutating func add(width: CGFloat, advance: CGFloat) {
            let delta = advance - width
            // The marker is rounded to a whole point. Cumulative error
            // distinguishes faces with similar individual character widths.
            discrepancy += delta
            error += min(4, abs(delta))
            distance += min(6, abs(discrepancy))
        }
    }

    private var key = ""
    private var size: CGFloat = 0
    private var markerHeight: CGFloat = 0
    private var last: (location: Int, rect: CGRect)?
    private var fits: [Fit] = []
    private var chosen = 0
    private var letters = 0
    private var samples = 0
    private var correction: CGFloat = 0
    private var lineHeight: CGFloat?
    private var usesMarker = false

    // Only the first measurement of a line needs an extra Accessibility call.
    func needsFrame(key: String, rect: CGRect, size: CGFloat) -> Bool {
        self.key != key || self.size != size || markerHeight != rect.height ||
            !usesMarker || last?.rect.minY != rect.minY
    }

    private mutating func start(key: String, size: CGFloat, height: CGFloat) {
        self = EditorMetrics()
        self.key = key
        self.size = size
        markerHeight = height
        var fonts = [NSFont.systemFont(ofSize: size)]
        if let inter = Self.inter { fonts.append(CTFontCreateWithFontDescriptor(inter, size, nil) as NSFont) }
        fonts += ["HelveticaNeue", "ArialMT", "Menlo-Regular", "TimesNewRomanPSMT"].compactMap { NSFont(name: $0, size: size) }
        fits = fonts.map { Fit(font: $0) }
    }

    private mutating func observe(_ run: String, advance: CGFloat) {
        guard samples < 20, advance > 0, !run.isEmpty, run.count <= 16,
              run.unicodeScalars.allSatisfy({ (32...126).contains($0.value) || (160...591).contains($0.value) }) else { return }
        let widths = fits.map { $0.width(of: run) }
        guard widths.contains(where: { abs($0 - advance) <= max(2, $0 * 0.1) }) else { return }
        for i in fits.indices { fits[i].add(width: widths[i], advance: advance) }
        samples += 1
        letters += run.count
        let scores = fits.map { fit -> CGFloat in
            let height = fit.font.ascender.rounded() - fit.font.descender.rounded()
            let mismatch = min(2, abs(height - markerHeight))
            return (fit.error + 0.5 * fit.distance) / CGFloat(samples) + 1.4 * mismatch
        }
        guard letters >= 4, let best = scores.indices.min(by: { scores[$0] < scores[$1] }) else { return }
        if scores[best] + 0.2 < scores[chosen] { chosen = best }
    }

    /// Rectangles use Accessibility coordinates (Y increases downward).
    /// A tight marker may start half a point below the line's center because
    /// the editor rounds the caret and the baseline in opposite directions.
    mutating func resolve(key: String, rect: CGRect, frame: CGRect?, location: Int,
                          before: String, size: CGFloat, marker: Bool) -> (rect: CGRect, font: NSFont, tracking: CGFloat) {
        if key != self.key || size != self.size || rect.height != markerHeight || marker != usesMarker || fits.isEmpty {
            start(key: key, size: size, height: rect.height)
            usesMarker = marker
        }
        if marker, let frame, frame.height >= rect.height, frame.height <= 2 * rect.height,
           abs(frame.midY - rect.midY) <= 0.51 {
            lineHeight = frame.height
            correction = frame.minY - rect.minY
        } else if marker, let last, location > last.location, location - last.location <= 4 {
            let step = rect.minY - last.rect.minY
            if step >= rect.height, step <= 2 * rect.height, rect.minX < last.rect.minX {
                lineHeight = step
                correction = -ceil((step - rect.height) / 2)
            }
        }
        if samples < 20, let last, last.rect.minY == rect.minY, location > last.location, location - last.location <= 16 {
            let n = location - last.location
            let run = String(decoding: before.utf16.suffix(n), as: UTF16.self)
            if run.utf16.count == n { observe(run, advance: rect.minX - last.rect.minX) }
        } else if last == nil, let frame, location == before.utf16.count, location <= 16,
                  lineHeight == frame.height {
            // Use the left edge only for a single tightly fitting line.
            observe(before, advance: rect.minX - frame.minX)
        }
        last = (location, rect)
        let fit = fits[chosen]
        let spacing = fit.discrepancy / CGFloat(max(1, letters))
        let tracking = letters >= 6 && abs(spacing) <= size * 0.025 ? spacing : 0
        var box = rect
        if let lineHeight {
            let height = fit.font.ascender.rounded() - fit.font.descender.rounded()
            box.origin.y += correction + floor((lineHeight - height) / 2)
            box.size.height = height
        }
        return (box, fit.font, tracking)
    }
}
