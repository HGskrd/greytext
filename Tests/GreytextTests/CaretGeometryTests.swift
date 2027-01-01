import XCTest
@testable import Greytext

final class CaretGeometryTests: XCTestCase {
    let glyph = CGRect(x: 100, y: 200, width: 8, height: 16)

    func testRejectsCaretAboveLastTypedGlyph() {
        let wrong = CGRect(x: 108, y: 184, width: 0, height: 16)
        XCTAssertEqual(CaretGeometry.bounds(insertion: wrong, previousGlyph: glyph),
                       CGRect(x: 108, y: 200, width: 0, height: 16))
    }

    func testPreservesWrappedCaretOnNextLine() {
        let wrapped = CGRect(x: 20, y: 216, width: 0, height: 16)
        XCTAssertEqual(CaretGeometry.bounds(insertion: wrapped, previousGlyph: glyph), wrapped)
    }

    func testFallsBackWhenEditorDoesNotExposeInsertionBounds() {
        XCTAssertEqual(CaretGeometry.bounds(insertion: nil, previousGlyph: glyph),
                       CGRect(x: 108, y: 200, width: 0, height: 16))
        XCTAssertNil(CaretGeometry.bounds(insertion: nil, previousGlyph: nil))
    }
}

import AppKit

extension CaretGeometryTests {
    func testRejectsUnusableRectanglesAndUsesTheInsertionOrigin() {
        let caret = CGRect(x: 25.25, y: 15, width: 1, height: 17)
        XCTAssertEqual(CaretGeometry.bounds(insertion: caret, previousGlyph: nil)?.minX, 25.25)
        for rect in [CGRect.zero, .infinite, .null, CGRect(x: 5, y: 8, width: 600, height: 35)] {
            XCTAssertNil(CaretGeometry.bounds(insertion: rect, previousGlyph: nil))
        }
    }

    func testHostBaselineAndBackingScale() {
        let font = NSFont.systemFont(ofSize: 15)
        let layout = NSLayoutManager()
        let box = CGRect(x: 88, y: 12, width: 0, height: layout.defaultLineHeight(for: font))
        let y = box.maxY - layout.defaultBaselineOffset(for: font)
        XCTAssertEqual(CaretGeometry.baseline(caret: box, font: font), y)
        XCTAssertEqual(CaretGeometry.baseline(caret: box.insetBy(dx: 0, dy: -2), font: font), y)
        XCTAssertEqual(CaretGeometry.pixel(105.4, scale: 2), 105.5)
        XCTAssertEqual(CaretGeometry.pixel(105.4, scale: 1), 105)
        XCTAssertEqual(CaretGeometry.pixel(-3.3, scale: 2), -3.5)
    }

    func testAccessibilityFontsAndFallbacks() throws {
        func resolve(_ info: [String: Any]) -> NSFont? {
            AXReader.font(in: NSAttributedString(string: "é", attributes: [.init("AXFont"): info]))
        }
        XCTAssertEqual(resolve(["AXFontSize": 14])?.pointSize, 14)
        XCTAssertEqual(resolve(["AXFontSize": 13, "AXFontName": "Menlo-Regular"])?.fontName, "Menlo-Regular")
        XCTAssertEqual(resolve(["AXFontSize": 15, "AXFontName": ".SFNS-Bold"])?.fontName, NSFont.boldSystemFont(ofSize: 15).fontName)
        XCTAssertNil(resolve(["AXFontSize": Double.nan]))
        XCTAssertNil(resolve(["AXFontSize": 1000]))
        XCTAssertNil(AXReader.font(in: NSAttributedString(string: "")))
        let direct = NSFont.monospacedSystemFont(ofSize: 16, weight: .medium)
        XCTAssertEqual(AXReader.font(in: NSAttributedString(string: "a", attributes: [.font: direct])), direct)
    }
}

extension CaretGeometryTests {
    func testAutomaticMarkerAlignment() {
        var metrics = EditorMetrics()
        let frame = CGRect(x: 387, y: 887, width: 1000, height: 20)
        let marker = CGRect(x: 446, y: 889, width: 0, height: 17)
        let fit = metrics.resolve(key: "anonymous", rect: marker, frame: frame, location: 7,
                                  before: "Message", size: 14, marker: true)
        XCTAssertEqual(fit.font.fontName, "Inter-Regular")
        XCTAssertEqual(fit.rect.minY, 888)
        XCTAssertEqual(fit.rect.minX, marker.minX)
        XCTAssertFalse(metrics.needsFrame(key: "anonymous", rect: marker, size: 14))
        XCTAssertTrue(metrics.needsFrame(key: "anonymous", rect: marker.offsetBy(dx: 0, dy: 20), size: 14))
        let wrapped = metrics.resolve(key: "anonymous", rect: marker.offsetBy(dx: -45, dy: 20),
                                      frame: nil, location: 8, before: "Message!", size: 14, marker: true)
        XCTAssertEqual(wrapped.rect.minY, 908)
        let other = metrics.resolve(key: "other", rect: marker, frame: nil, location: 7,
                                    before: "Message", size: 14, marker: true)
        XCTAssertEqual(other.rect, marker)
        XCTAssertEqual(other.font, NSFont.systemFont(ofSize: 14))
        XCTAssertEqual(other.tracking, 0)
    }

    func testLearnsFixedWidthAndResetsOnZoom() {
        var metrics = EditorMetrics()
        let font = NSFont(name: "Menlo", size: 14)!
        var text = ""
        for letter in "illlWWW...iiii" {
            text.append(letter)
            let x = (text as NSString).size(withAttributes: [.font: font]).width.rounded()
            let fit = metrics.resolve(key: "editor", rect: CGRect(x: x, y: 12, width: 0, height: 16),
                                      frame: nil, location: text.count, before: text, size: 14, marker: true)
            if text.count > 8 { XCTAssertEqual(fit.font.fontName, font.fontName) }
        }
        let zoom = metrics.resolve(key: "editor", rect: CGRect(x: 50, y: 30, width: 0, height: 24),
                                   frame: nil, location: 5, before: "large", size: 20, marker: true)
        XCTAssertEqual(zoom.font, NSFont.systemFont(ofSize: 20))
    }
}
