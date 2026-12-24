// Draws Latch's app icon: one brass barrel bolt, shot, on a green field, on the macOS icon grid (Fable's design,
// chosen 24 Dec 2026). Mirrors src/icon-bolt.svg; with the argument 16 it draws src/icon-bolt-16.svg, the
// 16 px (1x) drawing with the brass snapped to whole pixels.
// The context is flipped (y down), so every number below is the SVG's. Shadow offsets stay in device space (y up),
// which is why they are negative.
// Usage: swift icon/make-icon.swift out.png        → 1024 × 1024
//        swift icon/make-icon.swift out.png 16     → 16 × 16 (replaces sips' icon_16x16.png)
// From designer/work/2026-12-24-latch-icon/final/ (SPEC.md there has the geometry), unchanged.
import AppKit

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"
let small = CommandLine.arguments.count > 2 && CommandLine.arguments[2] == "16"
let px = small ? 16 : 1024
let k = CGFloat(px) / 1024            // scale from the 1024 drawing to the output; shadows are scaled by hand
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let cg = NSGraphicsContext.current!.cgContext
cg.translateBy(x: 0, y: CGFloat(px)); cg.scaleBy(x: k, y: -k)

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255, blue: CGFloat(hex & 0xff) / 255, alpha: a)
}
typealias Stops = [(CGFloat, UInt32)]
func gradient(_ s: Stops) -> CGGradient {
    CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: s.map { rgb($0.1).cgColor } as CFArray, locations: s.map(\.0))!
}
func rounded(_ r: CGRect, _ radius: CGFloat) -> NSBezierPath { NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius) }

/// Fills `path` with a gradient over its own box (the SVGs use objectBoundingBox): top→bottom, or left→right.
func fill(_ path: NSBezierPath, _ s: Stops, across: Bool = false) {
    let b = path.bounds
    cg.saveGState(); path.addClip()
    cg.drawLinearGradient(gradient(s), start: CGPoint(x: b.minX, y: b.minY),
                          end: across ? CGPoint(x: b.maxX, y: b.minY) : CGPoint(x: b.minX, y: b.maxY),
                          options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    cg.restoreGState()
}
/// Fills `path` with a radial gradient centred at (cx, cy) of its box, radius r × its width, padded past the end.
func fillRadial(_ path: NSBezierPath, _ s: Stops, cx: CGFloat, cy: CGFloat, r: CGFloat) {
    let b = path.bounds, c = CGPoint(x: b.minX + cx * b.width, y: b.minY + cy * b.height)
    cg.saveGState(); path.addClip()
    cg.drawRadialGradient(gradient(s), startCenter: c, startRadius: 0, endCenter: c, endRadius: r * b.width, options: [.drawsAfterEndLocation])
    cg.restoreGState()
}
func edge(_ path: NSBezierPath, _ w: CGFloat = 4) { path.lineWidth = w; rgb(0x6e4a17).setStroke(); path.stroke() }
/// Draws a group with one drop shadow under all of it, like an SVG filter on a <g>.
func shadowed(dy: CGFloat, blur: CGFloat, alpha: CGFloat, _ draw: () -> Void) {
    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -dy * k), blur: blur * k, color: NSColor.black.withAlphaComponent(alpha).cgColor)
    cg.beginTransparencyLayer(auxiliaryInfo: nil); draw(); cg.endTransparencyLayer()
    cg.restoreGState()
}

// Brass: Curtain's cord gold 0xd9a441 and its highlight 0xffe1a0, with darker steps.
let plateStops: Stops = [(0, 0xd9a441), (0.5, 0xb9842f), (1, 0x8a5e1f)]
let rodStops: Stops = [(0, 0xd9a441), (0.3, 0xfff0c8), (0.65, 0xf0cd7c), (1, 0xa8752a)]
let stalkStops: Stops = [(0, 0x8a5e1f), (0.4, 0xffe1a0), (1, 0x9a6b24)]
let knobStops: Stops = [(0, 0xfff0c8), (0.45, 0xd9a441), (1, 0x7a5220)]

// macOS grid: an 824-point body inset 100, corner radius about 22.5 %, with a soft drop shadow (family).
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let shape = NSBezierPath(roundedRect: body, xRadius: 186, yRadius: 186)
cg.saveGState()
cg.setShadow(offset: CGSize(width: 0, height: -10 * k), blur: 28 * k, color: NSColor.black.withAlphaComponent(0.35).cgColor)
rgb(0x0c2824).setFill(); shape.fill()
cg.restoreGState()
cg.saveGState()
shape.addClip()

// Green field, and the faint sheen across the top (here under the brass, as in the SVG).
fill(NSBezierPath(rect: body), [(0, 0x2b6b5e), (1, 0x0c2824)])
let sheen = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                       colors: [NSColor.white.withAlphaComponent(0.10).cgColor, NSColor.white.withAlphaComponent(0).cgColor] as CFArray,
                       locations: [0, 1])!
cg.drawLinearGradient(sheen, start: CGPoint(x: 0, y: 100), end: CGPoint(x: 0, y: 360), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])

if !small {
    // Plate, rod (out of the plate, across the gap, under the keeper), keeper, handle turned down.
    let plate = rounded(CGRect(x: 156, y: 312, width: 480, height: 260), 44)
    shadowed(dy: 14, blur: 24, alpha: 0.5) { fill(plate, plateStops); edge(plate) }
    let rod = rounded(CGRect(x: 204, y: 390, width: 600, height: 104), 52)
    fill(rod, rodStops); edge(rod)
    let keeper = rounded(CGRect(x: 712, y: 312, width: 156, height: 260), 44)
    shadowed(dy: 14, blur: 24, alpha: 0.5) { fill(keeper, plateStops); edge(keeper) }
    let stalk = rounded(CGRect(x: 388, y: 442, width: 64, height: 200), 32)
    let knob = NSBezierPath(ovalIn: CGRect(x: 420 - 66, y: 646 - 66, width: 132, height: 132))
    shadowed(dy: 14, blur: 24, alpha: 0.5) {
        fill(stalk, stalkStops, across: true); edge(stalk)
        fillRadial(knob, knobStops, cx: 0.36, cy: 0.32, r: 0.75); edge(knob)
    }
} else {
    // 16 px: every brass edge on a whole pixel (multiples of 64); no edges, shadows or stalk.
    fill(rounded(CGRect(x: 192, y: 320, width: 448, height: 256), 32), plateStops)      // plate, px 3–10 × 5–9
    fill(NSBezierPath(rect: CGRect(x: 256, y: 384, width: 576, height: 128)), rodStops)  // rod, px 4–13 × 6–8
    fill(rounded(CGRect(x: 704, y: 320, width: 128, height: 256), 32), plateStops)      // keeper, px 11–13 × 5–9
    fillRadial(rounded(CGRect(x: 384, y: 576, width: 128, height: 128), 40), knobStops, cx: 0.36, cy: 0.32, r: 0.75)  // knob, px 6–8 × 9–11
}
cg.restoreGState()

// A hairline edge to keep the shape crisp on dark menus and docks (family).
shape.lineWidth = 2
NSColor.white.withAlphaComponent(0.08).setStroke(); shape.stroke()

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
