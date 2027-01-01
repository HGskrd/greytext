import AppKit
import ApplicationServices

/// What the focused text field looks like right now.
struct FieldSnapshot {
    let element: AXUIElement
    let key: String          // identity of the element, for the typing tracker
    let bundleID: String
    let loc: Int             // cursor position, UTF-16 units
    let selLen: Int
    let before: String       // up to `window` UTF-16 units of text before the cursor
    let total: Int?
    let atLineEnd: Bool      // nothing but a line break (or nothing) after the cursor
    var atFieldStart: Bool { loc - before.utf16.count == 0 }
}

enum AXRead {
    case none                // no readable text field has focus
    case secure              // a password field: never read
    case excluded(String)
    case sameField           // pre-key check: no new baseline needed
    case field(FieldSnapshot)
}

/// Thin wrapper over the Accessibility API. Reads only the focused element.
final class AXReader {
    private let systemWide = AXUIElementCreateSystemWide()
    static let window = 256
    /// Dictation lands a paragraph at a time, so look back much further.
    static let dictationWindow = 8_000

    init() {
        AXUIElementSetMessagingTimeout(systemWide, 0.15)   // never hang on a busy app
    }

    private func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }

    private func param(_ el: AXUIElement, _ name: String, _ arg: CFTypeRef) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyParameterizedAttributeValue(el, name as CFString, arg, &v) == .success ? v : nil
    }

    private func axRange(_ loc: Int, _ len: Int) -> CFTypeRef? {
        var r = CFRange(location: loc, length: len)
        return AXValueCreate(.cfRange, &r)
    }

    private func string(_ el: AXUIElement, _ loc: Int, _ len: Int) -> String? {
        guard len > 0, let r = axRange(loc, len) else { return nil }
        return param(el, kAXStringForRangeParameterizedAttribute, r) as? String
    }

    /// The system-wide query fails now and then for no visible reason; the
    /// frontmost app itself still answers.
    private func focusedElement() -> AXUIElement? {
        func focus(_ el: AXUIElement) -> AXUIElement? {
            guard let v = attr(el, kAXFocusedUIElementAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
            return (v as! AXUIElement)
        }
        return focus(systemWide) ?? NSWorkspace.shared.frontmostApplication.flatMap {
            focus(AXUIElementCreateApplication($0.processIdentifier))
        }
    }

    func read(isExcluded: (String) -> Bool, skippingKey: String? = nil, window: Int = AXReader.window) -> AXRead {
        guard let el = focusedElement() else { return .none }

        // Password fields are identified before any text attribute is touched.
        if (attr(el, kAXSubroleAttribute) as? String) == (kAXSecureTextFieldSubrole as String) { return .secure }

        var pid: pid_t = 0
        guard AXUIElementGetPid(el, &pid) == .success,
              let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return .none }
        // Check the app before requesting *any* text or selection attributes.
        guard !isExcluded(bundleID) else { return .excluded(bundleID) }
        let key = "\(pid):\(CFHash(el))"
        // On key-down, inspect text only when focus has actually changed.
        if key == skippingKey { return .sameField }

        guard let rv = attr(el, kAXSelectedTextRangeAttribute), CFGetTypeID(rv) == AXValueGetTypeID() else { return .none }
        var sel = CFRange()
        guard AXValueGetValue(rv as! AXValue, .cfRange, &sel), sel.location >= 0, sel.length >= 0 else { return .none }
        let loc = sel.location
        var total = attr(el, kAXNumberOfCharactersAttribute) as? Int
        var wholeValue: NSString?
        func wholeText() -> NSString? {
            if let wholeValue { return wholeValue }
            wholeValue = (attr(el, kAXValueAttribute) as? String).map { $0 as NSString }
            return wholeValue
        }
        if total == nil { total = wholeText()?.length }
        if let total, loc > total || sel.length > total - loc { return .none }

        let start = max(0, loc - window)
        var before = ""
        if loc > start {
            if let s = string(el, start, loc - start) {
                before = s
            } else if let ns = wholeText() {
                guard loc <= ns.length else { return .none }
                before = ns.substring(with: NSRange(location: start, length: loc - start))
            } else {
                return .none
            }
        }
        // The app may hand back a different length than asked for; trust what we got.
        guard before.utf16.count == loc - start else { return .none }

        // Unknown next-character bounds must not place an overlay over existing text.
        var atLineEnd = total == loc
        if !atLineEnd {
            if let next = string(el, loc, 1), let ch = next.first {
                atLineEnd = ch.isNewline
            } else if let whole = wholeText(), loc < whole.length {
                atLineEnd = CharacterSet.newlines.contains(UnicodeScalar(whole.character(at: loc)) ?? " ")
            }
        }
        return .field(FieldSnapshot(element: el, key: key, bundleID: bundleID,
                                    loc: loc, selLen: sel.length, before: before, total: total, atLineEnd: atLineEnd))
    }

    struct Placement {
        let rect: CGRect    // Cocoa coordinates, origin at the bottom left
        let font: NSFont?
        var tracking: CGFloat = 0
    }

    private var metrics = EditorMetrics()
    private var markerField: String?

    /// Some apps implement range geometry, others only text markers. Remember
    /// the working route for this field, never its text or font.
    func placement(_ f: FieldSnapshot) -> Placement? {
        guard let primary = NSScreen.screens.first else { return nil }
        let previous = f.before.last.flatMap { $0.isNewline ? nil : $0.utf16.count }
        func screen(_ box: CGRect, _ styled: NSAttributedString?, marker: Bool = false) -> Placement {
            var box = box
            var font = Self.font(in: styled)
            let attrs = styled.flatMap { $0.length > 0 ? $0.attributes(at: 0, effectiveRange: nil) : nil }
            let info = attrs?[.init("AXFont")] as? [String: Any]
            let named = attrs?[.font] is NSFont || ["AXFontName", "AXVisibleName", "AXFontFamily"].contains {
                (info?[$0] as? String)?.isEmpty == false
            }
            var tracking = (attrs?[.kern] as? NSNumber)?.doubleValue ?? 0
            if !named {
                let size = font?.pointSize ?? CaretGeometry.fallbackFont(height: box.height).pointSize
                var frame: CGRect?
                if marker, metrics.needsFrame(key: f.key, rect: box, size: size),
                   let value = attr(f.element, "AXFrame"), CFGetTypeID(value) == AXValueGetTypeID() {
                    var r = CGRect.zero
                    if AXValueGetValue(value as! AXValue, .cgRect, &r), !r.isEmpty, !r.isInfinite { frame = r }
                }
                let fit = metrics.resolve(key: f.key, rect: box, frame: frame, location: f.loc,
                                          before: f.before, size: size, marker: marker)
                box = fit.rect
                font = fit.font
                if attrs?[.kern] == nil { tracking = fit.tracking }
            } else {
                metrics = EditorMetrics()
            }
            let rect = CGRect(x: box.minX, y: primary.frame.maxY - box.maxY, width: 0, height: box.height)
            return Placement(rect: rect, font: font, tracking: tracking)
        }
        func bounds(_ attribute: String, _ range: CFTypeRef?) -> CGRect? {
            guard let range, let value = param(f.element, attribute, range),
                  CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
            var rect = CGRect.zero
            return AXValueGetValue(value as! AXValue, .cgRect, &rect) ? rect : nil
        }
        func native() -> Placement? {
            let last = previous.flatMap { axRange(f.loc - $0, $0) }
            guard let r = CaretGeometry.bounds(
                insertion: bounds(kAXBoundsForRangeParameterizedAttribute, axRange(f.loc, 0)),
                previousGlyph: bounds(kAXBoundsForRangeParameterizedAttribute, last)
            ) else { return nil }
            let styled = last.flatMap { param(f.element, kAXAttributedStringForRangeParameterizedAttribute, $0) as? NSAttributedString }
            markerField = nil
            return screen(r, styled)
        }
        func web() -> Placement? {
            guard let selection = attr(f.element, "AXSelectedTextMarkerRange"),
                  let r = CaretGeometry.bounds(insertion: bounds("AXBoundsForTextMarkerRange", selection),
                                               previousGlyph: nil) else { return nil }
            markerField = f.key
            // Chromium often returns no AXFont for ordinary ranges, but does
            // include the rendered size for the character behind a text marker.
            var styled: NSAttributedString?
            if previous != nil, CFGetTypeID(selection) == AXTextMarkerRangeGetTypeID() {
                let end = AXTextMarkerRangeCopyEndMarker(selection as! AXTextMarkerRange)
                if let start = param(f.element, "AXPreviousTextMarkerForTextMarker", end),
                   CFGetTypeID(start) == AXTextMarkerGetTypeID() {
                    let one = AXTextMarkerRangeCreate(nil, start as! AXTextMarker, end)
                    styled = param(f.element, "AXAttributedStringForTextMarkerRange", one) as? NSAttributedString
                }
            }
            if Self.font(in: styled) != nil { return screen(r, styled, marker: true) }
            if let previous, let range = axRange(f.loc - previous, previous) {
                styled = param(f.element, kAXAttributedStringForRangeParameterizedAttribute, range) as? NSAttributedString
            }
            return screen(r, styled, marker: true)
        }
        return markerField == f.key ? web() ?? native() : native() ?? web()
    }

    static func font(in styled: NSAttributedString?) -> NSFont? {
        guard let styled, styled.length > 0 else { return nil }
        let attributes = styled.attributes(at: 0, effectiveRange: nil)
        if let direct = attributes[.font] as? NSFont, (6...128).contains(direct.pointSize) { return direct }
        guard let info = attributes[.init("AXFont")] as? [String: Any],
              let size = (info["AXFontSize"] as? NSNumber)?.doubleValue, (6...128).contains(size) else { return nil }
        if let name = info["AXFontName"] as? String, name.hasPrefix(".SF") || name.hasPrefix(".AppleSystem") {
            let weight: NSFont.Weight = name.contains("Bold") ? .bold : name.contains("Semibold") ? .semibold : .regular
            let base = name.contains("Mono") ? NSFont.monospacedSystemFont(ofSize: size, weight: weight)
                                             : NSFont.systemFont(ofSize: size, weight: weight)
            return name.contains("Italic") ? NSFontManager.shared.convert(base, toHaveTrait: .italicFontMask) : base
        }
        for key in ["AXFontName", "AXVisibleName", "AXFontFamily"] {
            if let name = info[key] as? String, let font = NSFont(name: name, size: size) { return font }
        }
        return .systemFont(ofSize: size)
    }

    /// Electron apps only build their accessibility tree when asked.
    func wakeAccessibility(pid: pid_t) {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }
}
