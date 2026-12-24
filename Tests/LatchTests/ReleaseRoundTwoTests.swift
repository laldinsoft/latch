import AppKit
import CoreGraphics
import Foundation
import LatchCore
import XCTest
@testable import Latch

/// QA's 0.1.0 review (`2026-12-24-qa-latch-0.1.0`): the three login simulations, the ordinary case, and the
/// two small fixes, asserting the fixed behaviour. All stand-ins.
@MainActor
final class ReleaseRoundTwoTests: XCTestCase {
    private let ambiguous = DesktopReading(onConsole: true, screenLockKey: false, loginWindowFront: nil)
    private let clear = DesktopReading(onConsole: true, screenLockKey: false, loginWindowFront: false)

    /// QA's first two: a "locked" (or session resigned) notice; 100 ms later Lock inside a menu with the
    /// session unreadable; the menu closes 100 ms later with console true, no key, unknown front app. Was:
    /// blocking and "Locked". Now refused: the request waited, and the sign is 0.2 s old.
    func testALockAskedForInAMenuJustAfterALockScreenSignIsRefused() {
        for resign in [false, true] {
            let r = Rig()
            if resign { r.lock.session(active: false) } else { r.lock.screen(locked: true) }
            r.advance(0.1)
            r.busy = true
            r.system.desktop = DesktopReading(onConsole: nil)
            r.lock.lock(requestedAt: r.monotonic)
            r.advance(0.1)
            r.system.desktop = ambiguous
            r.busy = false
            r.runIdle()
            XCTAssertEqual(r.input.starts, 0, "resign \(resign)")
            XCTAssertFalse(r.lock.isEngaged)
            XCTAssertEqual(r.lock.protection, .off)
        }
    }

    /// QA's third: no unlock notice for 60 s, then a fresh "locked" notice, then Lock 100 ms later with
    /// the same ambiguous reading. Was: the grace dated from the first notice, and it locked. Now the new
    /// notice restarts it: refused.
    func testAFreshLockedNoticeRestartsTheGrace() {
        let r = Rig()
        r.lock.screen(locked: true)
        r.advance(60)
        r.lock.screen(locked: true)
        r.advance(0.1)
        r.system.desktop = ambiguous
        r.lock.lock()
        XCTAssertEqual(r.input.starts, 0)
        XCTAssertEqual(r.lock.desktop, .screenLocked, "a fresh sign: the lock screen, not 'can't tell'")
        guard case .desktopNotConfirmed = r.refused.first?.first else { return XCTFail("\(r.refused)") }
    }

    /// The ordinary case: the "unlocked" notice was missed a minute ago, the desktop reads clearly now,
    /// and Lock works.
    func testAMissedNoticeAMinuteAgoAndAClearDesktopLocks() {
        for busy in [false, true] {
            let r = Rig()
            r.lock.screen(locked: true)
            r.advance(60)
            r.system.desktop = clear
            r.busy = busy
            r.lock.lock(requestedAt: r.monotonic)
            if busy { r.busy = false; r.runIdle() }
            XCTAssertTrue(r.refused.isEmpty, "busy \(busy)")
            XCTAssertEqual(r.lock.phase, .locked)
            XCTAssertEqual(r.lock.protection, .on)
        }
    }

    /// Both conditions, one at a time: any sign in the last 5 s, or anything unclear now, refuses.
    func testTheRequestStandsForTheDesktopOnlyWhenBothHold() {
        let unclear: [DesktopReading] = [ambiguous, DesktopReading(onConsole: nil),
                                         DesktopReading(onConsole: false),
                                         DesktopReading(onConsole: true, screenLockKey: true, loginWindowFront: false),
                                         DesktopReading(onConsole: true, screenLockKey: false, loginWindowFront: true)]
        for reading in unclear {
            let r = Rig()
            r.lock.screen(locked: true)
            r.advance(60)
            r.system.desktop = reading
            r.lock.lock()
            XCTAssertEqual(r.input.starts, 0, "\(reading)")
        }
        // A sign while the request waits for the menu restarts the time.
        let r = Rig()
        r.lock.screen(locked: true)
        r.advance(60)
        r.system.desktop = clear
        r.busy = true
        r.lock.lock(requestedAt: r.monotonic)
        r.lock.session(active: false)
        r.lock.session(active: true)     // a return, but a session change just now
        r.lock.screen(locked: true)
        r.advance(1)
        r.busy = false
        r.runIdle()
        XCTAssertEqual(r.input.starts, 0)
        // Five seconds on, with a clear reading, a fresh request locks.
        r.advance(5)
        r.lock.lock()
        XCTAssertEqual(r.lock.phase, .locked)
    }

    // MARK: P3

    /// During a prompt with no click route, the warning doesn't say "click to unlock"; once the prompt
    /// closes it does again.
    func testNoClickToUnlockWhileThePromptIsUp() {
        let r = Rig()
        r.engage()
        r.system.secure = .on(owner: "Terminal", isPrompt: false, pid: 9)
        r.advance(1); r.lock.watchdogTick()
        XCTAssertEqual(r.notice.warning, Strings.typingLeaksNotice("Terminal"))
        r.input.press(.escape)
        for _ in 0..<2 { r.advance(0.2); r.lock.routingTick() }
        XCTAssertTrue(r.notice.warningOnScreen)
        XCTAssertEqual(r.notice.warning, Strings.typingLeaksLine("Terminal"))
        XCTAssertFalse(r.notice.warning?.contains("click") ?? true)
        r.auth.answer(.cancelled)
        XCTAssertEqual(r.notice.warning, Strings.typingLeaksNotice("Terminal"), "the click works again")
    }

    /// A long recovery path wraps in the menu without losing a character.
    func testALongPathWrapsWithEveryCharacter() {
        _ = NSApplication.shared
        let paths = ["/private/var/folders/xy/9q8w7e6r5t4y3u2i1o0p_abcdefgh/T/LatchUpdate-0123456789ABCDEF0123456789ABCDEF/Latch.app",
                     "/Users/someone/My  Apps/Old · Copies/Latch 0.1.0 (the one before the update, kept for now).app",
                     "/Volumes/External/" + String(repeating: "VeryLongFolderNameWithoutSpaces", count: 4) + "/Latch.app"]
        for path in paths {
            let text = Strings.statusWithLeftover(Strings.statusInstalled("0.2.0"), path)
            let lines = MenuBarController.wrap(text, width: MenuBarController.lineWidth)
            XCTAssertGreaterThan(lines.count, 1, path)
            XCTAssertEqual(lines.joined(), text, "every character, in order")
            let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            MenuBarController.setLine(item, text)
            let menu = NSMenu()
            menu.addItem(item)
            XCTAssertLessThanOrEqual(menu.size.width, MenuBarController.lineWidth + 80, path)
            XCTAssertEqual(item.attributedTitle?.string.replacingOccurrences(of: "\n", with: ""), text)
        }
    }
}
