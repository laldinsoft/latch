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

    func testTheGlyphsMatchTheDesignersRendering() throws {
        for locked in [false, true] {
            for scale in [1, 2] {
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
