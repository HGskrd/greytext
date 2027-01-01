import AppKit
import ApplicationServices
import GhostCore
import XCTest
@testable import Greytext

/// Opt-in comparison with a real, background TextEdit window. Reads only the
/// named fixture. No keyboard events, focus, selection or document changes.
final class AlignmentRenderTests: XCTestCase {
    private func attribute(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success ? value : nil
    }

    private func area(_ node: AXUIElement, depth: Int = 0) -> AXUIElement? {
        guard depth < 10 else { return nil }
        if attribute(node, "AXRole") as? String == "AXTextArea" { return node }
        for child in attribute(node, "AXChildren") as? [AXUIElement] ?? [] {
            if let match = area(child, depth: depth + 1) { return match }
        }
        return nil
    }

    func testTextEditAlignment() throws {
        let env = ProcessInfo.processInfo.environment
        guard let pid = Int32(env["GREYTEXT_ALIGNMENT_PID"] ?? ""), let folder = env["GREYTEXT_RENDER_DIR"] else {
            throw XCTSkip("Set GREYTEXT_ALIGNMENT_PID and GREYTEXT_RENDER_DIR with the TextEdit fixture open")
        }
        _ = NSApplication.shared
        let app = AXUIElementCreateApplication(pid)
        XCTAssertEqual(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier, "com.apple.TextEdit")
        let window = try XCTUnwrap((attribute(app, "AXWindows") as? [AXUIElement])?.first {
            (attribute($0, "AXTitle") as? String)?.hasPrefix("Greytext Alignment 01") == true
        })
        let field = try XCTUnwrap(area(window))
        let phrase = "Hello there"
        let line = phrase + " " + phrase
        let content = Array(repeating: line + "\n", count: 5).joined() + phrase
        try XCTSkipUnless(attribute(field, "AXValue") as? String == content, "Expected the exact fixture")
        let ax = AXReader()
        let overlay = OverlayWindow()
        defer { overlay.hide() }
        let url = URL(fileURLWithPath: folder)
        let suggestion = Suggestion(text: " " + phrase, confidence: 1, probs: Array(repeating: 1, count: 12), head: 12)
        let primary = try XCTUnwrap(NSScreen.screens.first)
        let initial = NSWorkspace.shared.frontmostApplication?.processIdentifier
        for lineNumber in 0..<6 {
            let at = lineNumber * (line.utf16.count + 1) + phrase.utf16.count
            let f = FieldSnapshot(element: field, key: "fixture", bundleID: "com.apple.TextEdit", loc: at, selLen: 0,
                                  before: String(content.prefix(at)), total: content.utf16.count, atLineEnd: true)
            let placement = try XCTUnwrap(ax.placement(f)), caret = placement.rect
            let font = try XCTUnwrap(placement.font)
            let dx: CGFloat = -4000
            overlay.show(suggestion, at: caret.offsetBy(dx: dx, dy: 0), font: font)
            let panel = try XCTUnwrap(NSApp.windows.compactMap { $0 as? NSPanel }.first { $0.ignoresMouseEvents && $0.isVisible && $0.level == .statusBar })
            let view = try XCTUnwrap(panel.contentView)
            view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: url.appendingPathComponent("row-\(lineNumber).png"))
            print("ALIGN", lineNumber, font.fontName, font.pointSize, "caret", caret.minX, primary.frame.maxY-caret.maxY, "panel", panel.frame.minX-dx, primary.frame.maxY-panel.frame.maxY, "scale", panel.backingScaleFactor)
        }
        XCTAssertEqual(initial, NSWorkspace.shared.frontmostApplication?.processIdentifier)
    }
}

extension AlignmentRenderTests {
    /// Render at the measured typed caret without editing a chat.
    func testSignalComposerInk() throws {
        _ = NSApplication.shared
        let box = CGRect(x: -4000, y: 300, width: 0, height: 20)
        var metrics = EditorMetrics()
        let marker = CGRect(x: box.minX, y: 2, width: 0, height: 17)
        let fit = metrics.resolve(key: "editor", rect: marker, frame: CGRect(x: box.minX - 59, y: 0, width: 600, height: 20),
                                  location: 7, before: "Message", size: 14, marker: true)
        let style = AXReader.Placement(rect: CGRect(x: box.minX, y: box.maxY - fit.rect.maxY, width: 0, height: fit.rect.height),
                                       font: fit.font, tracking: fit.tracking)
        let overlay = OverlayWindow()
        defer { overlay.hide() }
        let suggestion = Suggestion(text: "Message", confidence: 1, probs: Array(repeating: 1, count: 7), head: 7)
        overlay.show(suggestion, at: style.rect, font: style.font, tracking: style.tracking)
        let panel = try XCTUnwrap(NSApp.windows.compactMap { $0 as? NSPanel }.first { $0.ignoresMouseEvents && $0.isVisible && $0.level == .statusBar })
        let view = try XCTUnwrap(panel.contentView)
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let scale = panel.backingScaleFactor
        let pixels = (0..<bitmap.pixelsHigh).flatMap { y in
            (0..<bitmap.pixelsWide).compactMap { x -> CGPoint? in
                guard let c = bitmap.colorAt(x: x, y: y), c.alphaComponent > 0.2 else { return nil }
                let top = box.maxY - panel.frame.maxY + CGFloat(y) / scale
                if top >= 16 { return nil } // underline and descenders
                return CGPoint(x: panel.frame.minX - box.minX + CGFloat(x) / scale, y: top)
            }
        }
        XCTAssertEqual(try XCTUnwrap(pixels.map(\.x).max()), 58, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(pixels.map(\.y).min()), 4.5, accuracy: 1)
        if let dir = ProcessInfo.processInfo.environment["GREYTEXT_RENDER_DIR"] {
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("signal-ink.png"))
            print("Signal ink origin", panel.frame.minX - box.minX, box.maxY - panel.frame.maxY, scale)
        }
    }
}
