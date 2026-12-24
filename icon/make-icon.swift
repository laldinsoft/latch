// PLACEHOLDER icon until the designer's: a lit, readable screen held shut by a small brass latch,
// on the macOS icon grid, in the family of Curtain's make-icon.swift.
// Usage: swift icon/make-icon.swift out.png
import AppKit

let size: CGFloat = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let cg = NSGraphicsContext.current!.cgContext

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255, blue: CGFloat(hex & 0xff) / 255, alpha: a)
}
func linear(_ colors: [NSColor], _ locations: [CGFloat], from: CGPoint, to: CGPoint) {
    let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors.map(\.cgColor) as CFArray, locations: locations)!
    cg.drawLinearGradient(g, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

// macOS grid: an 824-point body inset 100, corner radius about 22.5 %, with a soft drop shadow.
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let shape = NSBezierPath(roundedRect: body, xRadius: 186, yRadius: 186)
cg.saveGState()
cg.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: NSColor.black.withAlphaComponent(0.35).cgColor)
rgb(0x1c2233).setFill(); shape.fill()
cg.restoreGState()
cg.saveGState()
shape.addClip()
linear([rgb(0x3a4560), rgb(0x161a26)], [0, 1], from: CGPoint(x: 0, y: body.maxY), to: CGPoint(x: 0, y: body.minY))

// The screen: lit, with lines of "text" on it, so it reads as on and readable.
let screen = CGRect(x: 200, y: 330, width: 624, height: 470)
let screenPath = NSBezierPath(roundedRect: screen, xRadius: 36, yRadius: 36)
cg.saveGState()
cg.setShadow(offset: CGSize(width: 0, height: -6), blur: 16, color: NSColor.black.withAlphaComponent(0.45).cgColor)
rgb(0x0e1220).setFill(); screenPath.fill()
cg.restoreGState()
cg.saveGState(); screenPath.addClip()
linear([rgb(0xdff1ff), rgb(0x9fd0f5)], [0, 1], from: CGPoint(x: 0, y: screen.maxY), to: CGPoint(x: 0, y: screen.minY))
for (i, width) in [420, 360, 450, 300, 390].enumerated() {
    let line = NSBezierPath(roundedRect: CGRect(x: 260, y: 720 - CGFloat(i) * 62, width: CGFloat(width), height: 24), xRadius: 12, yRadius: 12)
    rgb(0x3d6a96, 0.55).setFill(); line.fill()
}
cg.restoreGState()

// The latch: a brass bar across the foot of the screen, a keeper on the frame and a round knob.
let brass = [rgb(0xffe19a), rgb(0xd9a441), rgb(0x9c6b1f)]
let keeper = NSBezierPath(roundedRect: CGRect(x: 452, y: 236, width: 120, height: 128), xRadius: 22, yRadius: 22)
cg.saveGState()
cg.setShadow(offset: CGSize(width: 0, height: -5), blur: 10, color: NSColor.black.withAlphaComponent(0.5).cgColor)
rgb(0xb7852f).setFill(); keeper.fill()
cg.restoreGState()
cg.saveGState(); keeper.addClip()
linear(brass, [0, 0.5, 1], from: CGPoint(x: 0, y: 364), to: CGPoint(x: 0, y: 236))
cg.restoreGState()
let bar = NSBezierPath(roundedRect: CGRect(x: 312, y: 296, width: 400, height: 56), xRadius: 28, yRadius: 28)
cg.saveGState()
cg.setShadow(offset: CGSize(width: 0, height: -6), blur: 12, color: NSColor.black.withAlphaComponent(0.5).cgColor)
rgb(0xc8943a).setFill(); bar.fill()
cg.restoreGState()
cg.saveGState(); bar.addClip()
linear(brass, [0, 0.45, 1], from: CGPoint(x: 0, y: 352), to: CGPoint(x: 0, y: 296))
cg.restoreGState()
let knob = NSBezierPath(ovalIn: CGRect(x: 664, y: 278, width: 92, height: 92))
cg.saveGState()
cg.setShadow(offset: CGSize(width: 0, height: -5), blur: 10, color: NSColor.black.withAlphaComponent(0.5).cgColor)
rgb(0xc8943a).setFill(); knob.fill()
cg.restoreGState()
cg.saveGState(); knob.addClip()
linear(brass, [0, 0.5, 1], from: CGPoint(x: 0, y: 370), to: CGPoint(x: 0, y: 278))
cg.restoreGState()

// A faint sheen across the top of the body, as on Apple's icons.
linear([NSColor.white.withAlphaComponent(0.10), NSColor.white.withAlphaComponent(0)], [0, 1],
       from: CGPoint(x: 0, y: body.maxY), to: CGPoint(x: 0, y: body.maxY - 260))
cg.restoreGState()

shape.lineWidth = 2
NSColor.white.withAlphaComponent(0.08).setStroke(); shape.stroke()

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
