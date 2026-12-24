import AppKit
import LatchCore

/// Latch's menu bar glyphs, drawn in code: a bolt and its keeper ring (Fable's design, chosen 24 Dec 2026).
/// Open: the bar drawn back out of the ring, knob up. Locked: the bar through the ring, knob down. Told apart by
/// shape, not colour. A template image, 21 × 18 pt, in the SVGs' coordinates (flipped, y down).
/// Copied from designer/work/2026-12-24-latch-icon/final/menubar-glyph.swift; only the accessibility words now come
/// from `Strings`. `icon/glyphs/` holds that script's PNGs, which the tests compare against.
func latchGlyph(locked: Bool) -> NSImage {
    let image = NSImage(size: NSSize(width: 21, height: 18), flipped: true) { _ in
        NSColor.black.set()
        // The keeper: a ring, 1.5 pt line.
        let keeper = NSBezierPath(roundedRect: NSRect(x: 15.75, y: 4.75, width: 4.5, height: 8.5), xRadius: 1.75, yRadius: 1.75)
        keeper.lineWidth = 1.5; keeper.stroke()
        if locked {
            // The bar through the ring; the handle turned down.
            NSBezierPath(roundedRect: NSRect(x: 3, y: 7.5, width: 15.5, height: 3), xRadius: 1.5, yRadius: 1.5).fill()
            NSBezierPath(rect: NSRect(x: 7, y: 9, width: 2, height: 5)).fill()
            NSBezierPath(ovalIn: NSRect(x: 8 - 2.5, y: 14.5 - 2.5, width: 5, height: 5)).fill()
        } else {
            // The bar drawn back, clear of the ring; the handle turned up.
            NSBezierPath(roundedRect: NSRect(x: 0.5, y: 7.5, width: 12.5, height: 3), xRadius: 1.5, yRadius: 1.5).fill()
            NSBezierPath(rect: NSRect(x: 4.5, y: 4, width: 2, height: 5)).fill()
            NSBezierPath(ovalIn: NSRect(x: 5.5 - 2.5, y: 3.5 - 2.5, width: 5, height: 5)).fill()
        }
        return true
    }
    image.isTemplate = true
    image.accessibilityDescription = locked ? Strings.glyphLocked : Strings.glyphOpen
    return image
}
