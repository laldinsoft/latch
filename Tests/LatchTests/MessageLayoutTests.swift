import AppKit
import LatchCore
import XCTest
@testable import Latch

/// The longer messages, laid out offscreen as the app lays them out: the on-screen panel's label
/// (`LockedNotice.layout`) and the menu's greyed lines (`MenuBarController.setLine`, measured by `NSMenu`).
/// Nothing is put on screen. The renders go to `.build/renders` (or `LATCH_RENDER_DIR`) as PNGs.
@MainActor
final class MessageLayoutTests: XCTestCase {
    /// A small screen (a 13-inch MacBook at its largest text setting is about this) and a common one.
    /// And narrower than any Mac's, to show a message wrapping rather than running off.
    private let screens: [(name: String, size: CGSize)] = [("1024x640", CGSize(width: 1024, height: 640)),
                                                          ("1440x900", CGSize(width: 1440, height: 900)),
                                                          ("640x480", CGSize(width: 640, height: 480))]
    private let longApp = "Microsoft Remote Desktop Beta"
    private var notices: [String] {
        [Strings.lockedNotice, Strings.stillLockedNotice, Strings.promptUnavailableNotice, Strings.typingLeaksNotice(nil),
         Strings.typingLeaksNotice(longApp), Strings.pausedUnknownNotice, Strings.stalledNotice(seconds: 120)]
    }
    private var menuLines: [String] {
        let failure = "The disk holding /Applications can't swap apps in one step, so Latch left this copy as it was. Download the new version from GitHub and replace the app by hand."
        return [Strings.unlockHint, Strings.shortcutTaken(.standard), Strings.accessNeeded,
                Strings.lockedLine, Strings.verifyingLine, Strings.pausedLockScreenLine, Strings.pausedAwayLine,
                Strings.pausedUnknownLine, Strings.typingLeaksLine(longApp),
                Strings.statusReady("10.10.10", auto: true), Strings.statusReadyUnconfirmed("10.10.10"),
                Strings.statusWithLeftover(Strings.statusInstalled("10.10.10"), "/Users/firstname.lastname/Applications/Latch.app"),
                Strings.statusFailed(failure)]
    }

    override func setUp() async throws { _ = NSApplication.shared }

    func testEveryPanelMessageFitsASmallScreen() throws {
        for screen in screens {
            for text in notices {
                let label = NSTextField(labelWithString: "")
                let size = LockedNotice.layout(label, text, screenWidth: screen.size.width)
                XCTAssertLessThanOrEqual(size.width, screen.size.width - 2 * LockedNotice.screenMargin, "\(screen.name): \(text)")
                // Every word is in the laid-out text, none cut: the label's own fitting size is what it got.
                let fit = label.sizeThatFits(NSSize(width: label.frame.width, height: .greatestFiniteMagnitude))
                XCTAssertLessThanOrEqual(fit.height, label.frame.height + 0.5, "\(screen.name): \(text)")
                XCTAssertLessThanOrEqual(fit.width, label.frame.width + 0.5, "\(screen.name): \(text)")
            }
        }
        // A narrower screen still: the longest message wraps rather than running off it.
        let label = NSTextField(labelWithString: "")
        let one = LockedNotice.layout(label, Strings.lockedNotice, screenWidth: 640).height
        let size = LockedNotice.layout(label, Strings.pausedUnknownNotice, screenWidth: 640)
        XCTAssertLessThanOrEqual(size.width, 640 - 2 * LockedNotice.screenMargin)
        XCTAssertGreaterThan(size.height, one, "wrapped onto more lines")
        try render()
    }

    func testEveryMenuLineFitsASmallScreen() {
        for text in menuLines {
            let menu = NSMenu()
            let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            MenuBarController.setLine(item, text)
            menu.addItem(item)
            XCTAssertLessThanOrEqual(menu.size.width, MenuBarController.lineWidth + 80, text)
            XCTAssertLessThanOrEqual(menu.size.width, screens[0].size.width - 48, text)
            // Nothing dropped by the wrapping: the same words, in order.
            let shown = (item.attributedTitle?.string ?? item.title).components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty && $0 != "·" }
            let words = text.components(separatedBy: .whitespaces).filter { !$0.isEmpty && $0 != "·" }
            XCTAssertEqual(shown, words, text)
        }
        let short = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        MenuBarController.setLine(short, Strings.lockedLine)
        XCTAssertNil(short.attributedTitle, "a line that fits stays as it is")
    }

    // MARK: Renders

    /// A stand-in for the panel's HUD material, which doesn't draw offscreen.
    private final class Plate: NSView {
        override func draw(_ dirtyRect: NSRect) {
            NSColor(white: 0.88, alpha: 1).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 12, yRadius: 12).fill()
        }
    }

    private func image(of view: NSView) -> NSBitmapImageRep {
        let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    private func render() throws {
        // `LATCH_RENDER_DIR`, or the package's own (ignored) `.build/renders`.
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let out = ProcessInfo.processInfo.environment["LATCH_RENDER_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? package.appendingPathComponent(".build/renders", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for screen in screens {
            // Each panel centred, as the app centres it (it shows one at a time, 14 % up the screen).
            let canvas = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(screen.size.width), pixelsHigh: Int(screen.size.height),
                                          bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                          colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: canvas)
            NSColor(calibratedRed: 0.25, green: 0.35, blue: 0.45, alpha: 1).setFill()
            NSRect(origin: .zero, size: CGSize(width: canvas.pixelsWide, height: canvas.pixelsHigh)).fill()
            var y = CGFloat(canvas.pixelsHigh) - 20
            for text in notices {
                let label = NSTextField(labelWithString: "")
                let size = LockedNotice.layout(label, text, screenWidth: screen.size.width)
                let plate = Plate(frame: NSRect(origin: .zero, size: size))
                label.frame.origin = CGPoint(x: LockedNotice.padding.width, y: LockedNotice.padding.height)
                label.textColor = .black
                plate.addSubview(label)
                y -= size.height + 16
                image(of: plate).draw(in: NSRect(x: (screen.size.width - size.width) / 2, y: y, width: size.width, height: size.height))
            }
            // The screen's edges.
            NSColor.white.setStroke()
            NSBezierPath(rect: NSRect(x: 0.5, y: 0.5, width: screen.size.width - 1, height: CGFloat(canvas.pixelsHigh) - 1)).stroke()
            NSGraphicsContext.restoreGraphicsState()
            try canvas.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent("panel-\(screen.name).png"))
        }
        // The menu's greyed lines as the menu lays them out, in a column of the menu's own width.
        let menu = NSMenu()
        for text in menuLines {
            let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            MenuBarController.setLine(item, text)
            menu.addItem(item)
        }
        let width = menu.size.width, font = NSFont.menuFont(ofSize: 0)
        var blocks: [NSAttributedString] = menu.items.map {
            $0.attributedTitle ?? NSAttributedString(string: $0.title, attributes: [.font: font, .foregroundColor: NSColor.disabledControlTextColor])
        }
        blocks = blocks.map { NSAttributedString(string: $0.string, attributes: [.font: font, .foregroundColor: NSColor.darkGray]) }
        let heights = blocks.map { ceil($0.boundingRect(with: NSSize(width: width, height: 1000), options: .usesLineFragmentOrigin).height) + 8 }
        let total = heights.reduce(0, +) + 20
        let sheet = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(screens[0].size.width), pixelsHigh: Int(total), bitsPerSample: 8,
                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: sheet)
        NSColor(calibratedRed: 0.25, green: 0.35, blue: 0.45, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: sheet.pixelsWide, height: sheet.pixelsHigh).fill()
        NSColor(white: 0.96, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: 10, y: 5, width: width, height: total - 10), xRadius: 8, yRadius: 8).fill()
        var y = total - 10
        for (block, h) in zip(blocks, heights) {
            y -= h
            block.draw(with: NSRect(x: 24, y: y + 4, width: width - 28, height: h), options: .usesLineFragmentOrigin)
        }
        NSGraphicsContext.restoreGraphicsState()
        try sheet.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent("menu-lines-1024.png"))
    }
}
