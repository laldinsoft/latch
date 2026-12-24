import AppKit
import LatchCore
import XCTest
@testable import Latch

/// The menu bar glyphs against the designer's own rendering of them (`icon/glyphs/`, made by the designer's
/// `menubar-glyph.swift`), drawn the same way: into a 21 × 18 pt bitmap at 1x and 2x.
@MainActor
final class MenuBarGlyphTests: XCTestCase {
    private var glyphs: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("icon/glyphs")
    }

    private func render(locked: Bool, scale: Int) -> NSBitmapImageRep {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 21 * scale, pixelsHigh: 18 * scale, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = NSSize(width: 21, height: 18)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        latchGlyph(locked: locked).draw(in: NSRect(x: 0, y: 0, width: 21, height: 18))
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    private func alpha(_ rep: NSBitmapImageRep) -> [Int] {
        (0..<rep.pixelsHigh).flatMap { y in (0..<rep.pixelsWide).map { x in Int(rep.colorAt(x: x, y: y)!.alphaComponent * 255 + 0.5) } }
    }

    /// 2x and up: the designer's drawing as it is. (At 1x it is snapped to whole pixels: see below.)
    func testTheGlyphsMatchTheDesignersRendering() throws {
        for locked in [false, true] {
            for scale in [2] {
                let name = "menubar-bolt-\(locked ? "locked" : "open")\(scale == 2 ? "@2x" : "").png"
                let reference = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: glyphs.appendingPathComponent(name))), name)
                let got = render(locked: locked, scale: scale)
                XCTAssertEqual(got.pixelsWide, reference.pixelsWide, name)
                XCTAssertEqual(got.pixelsHigh, reference.pixelsHigh, name)
                let worst = zip(alpha(got), alpha(reference)).map { abs($0 - $1) }.max() ?? 255
                XCTAssertLessThanOrEqual(worst, 2, "\(name): largest alpha difference \(worst)/255")
            }
        }
    }

    /// Alpha down one column, rows `rows`.
    private func column(_ rep: NSBitmapImageRep, x: Int, rows: ClosedRange<Int>) -> [Int] {
        rows.map { Int(rep.colorAt(x: x, y: $0)!.alphaComponent * 255 + 0.5) }
    }

    /// At 1x the design's bars sit on half pixels, so their edges blur over two rows (the designer's 1x
    /// PNGs show it). Snapped: each bar is three whole rows, the ring a whole column, nothing in between.
    func testAt1xStraightEdgesAreWholePixels() throws {
        let designer = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: glyphs.appendingPathComponent("menubar-bolt-open.png"))))
        XCTAssertTrue(column(designer, x: 10, rows: 6...11).contains { $0 > 10 && $0 < 245 }, "the design blurs at 1x")

        let open = render(locked: false, scale: 1), locked = render(locked: true, scale: 1)
        XCTAssertEqual(column(open, x: 10, rows: 5...11), [0, 0, 255, 255, 255, 0, 0], "the open bar: rows 7 to 9")
        XCTAssertEqual(column(locked, x: 12, rows: 5...11), [0, 0, 255, 255, 255, 0, 0], "the locked bar: rows 7 to 9")
        // Rows 7 to 10: the ring's straight side (its rounded corners start below row 11).
        XCTAssertEqual(column(open, x: 15, rows: 7...10), [255, 255, 255, 255], "the ring's left side, one column")
        XCTAssertEqual(column(open, x: 16, rows: 7...10), [0, 0, 0, 0], "and clear inside")
        XCTAssertEqual(column(open, x: 5, rows: 6...7), [255, 255], "the open handle, whole columns 5 and 6")
        XCTAssertEqual(column(open, x: 7, rows: 6...6), [0])
        // Size and states unchanged.
        XCTAssertEqual(open.pixelsWide, 21)
        XCTAssertEqual(open.pixelsHigh, 18)
        let changed = zip(alpha(open), alpha(locked)).filter { abs($0 - $1) > 128 }.count
        XCTAssertGreaterThan(changed, 25, "the two states still look different at 1x (\(changed) pixels)")
    }

    func testOpenAndLockedDifferByShapeAndAreTemplates() {
        let open = latchGlyph(locked: false), locked = latchGlyph(locked: true)
        for g in [open, locked] {
            XCTAssertTrue(g.isTemplate, "drawn in the menu bar's own colour, light or dark")
            XCTAssertEqual(g.size, NSSize(width: 21, height: 18))
        }
        XCTAssertEqual(open.accessibilityDescription, Strings.glyphOpen)
        XCTAssertEqual(locked.accessibilityDescription, Strings.glyphLocked)
        let a = alpha(render(locked: false, scale: 2)), b = alpha(render(locked: true, scale: 2))
        let changed = zip(a, b).filter { abs($0 - $1) > 128 }.count
        XCTAssertGreaterThan(changed, 100, "the two states must look clearly different (\(changed) pixels change)")
    }
}
