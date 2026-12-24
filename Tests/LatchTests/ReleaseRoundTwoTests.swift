import AppKit
import CoreGraphics
import Foundation
import LatchCore
import XCTest
@testable import Latch

/// A desktop reading per call, in order; the last one repeats.
@MainActor
private final class ReadSequence: SystemStateReading {
    let hasAccessibility = true
    var samples: [DesktopReading] = []
    func secureInput() -> SecureInputState { .off }
    func reading() -> DesktopReading { samples.count > 1 ? samples.removeFirst() : samples.first ?? DesktopReading(onConsole: nil) }
}

/// QA's 0.1.0 reviews (`2026-12-24-qa-latch-0.1.0`, `…-r2`): every login simulation is a refusal, since a
/// lock request is no proof that the desktop is back (0.1.0, round 3); then the two small fixes.
@MainActor
final class ReleaseRoundTwoTests: XCTestCase {
    private let ambiguous = DesktopReading(onConsole: true, screenLockKey: false, loginWindowFront: nil)
    private let clear = DesktopReading(onConsole: true, screenLockKey: false, loginWindowFront: false)

    /// QA's first two: a "locked" (or session resigned) notice; 100 ms later Lock inside a menu with the
    /// session unreadable; the menu closes 100 ms later with console true, no key, unknown front app.
    /// Refused.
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
    /// the same ambiguous reading. Refused.
    func testAFreshLockedNoticeAfterAMissedOneIsRefused() {
        let r = Rig()
        r.lock.screen(locked: true)
        r.advance(60)
        r.lock.screen(locked: true)
        r.advance(0.1)
        r.system.desktop = ambiguous
        r.lock.lock()
        XCTAssertEqual(r.input.starts, 0)
        XCTAssertFalse(r.refused.isEmpty)
    }

    /// The ordinary case: the "unlocked" notice was missed a minute ago and the desktop reads clearly
    /// now. Refused, directly or from a menu, with the alert that says what to do; after locking and
    /// unlocking with macOS, Lock works.
    func testAMissedNoticeAMinuteAgoIsRefusedUntilMacOSUnlocks() {
        for busy in [false, true] {
            let r = Rig()
            r.lock.screen(locked: true)
            r.advance(60)
            r.system.desktop = clear
            r.busy = busy
            r.lock.lock(requestedAt: r.monotonic)
            if busy { r.busy = false; r.runIdle() }
            XCTAssertEqual(r.refused, [[.desktopUnknown("Latch can't tell whether your desktop is back")]], "busy \(busy)")
            XCTAssertEqual(r.input.starts, 0)
            r.lock.screen(locked: true)    // Control–Command–Q
            r.lock.screen(locked: false)   // unlocked with macOS
            r.lock.lock()
            XCTAssertEqual(r.lock.phase, .locked, "busy \(busy)")
            XCTAssertEqual(r.lock.protection, .on)
        }
    }

    /// Every reading, clear or not, and every sign meanwhile: refused. A session return clears it.
    func testNoReadingMakesARequestProof() {
        let readings: [DesktopReading] = [clear, ambiguous, DesktopReading(onConsole: nil), DesktopReading(onConsole: false),
                                          DesktopReading(onConsole: true, screenLockKey: true, loginWindowFront: false),
                                          DesktopReading(onConsole: true, screenLockKey: false, loginWindowFront: true)]
        for reading in readings {
            for wait in [6.0, 60, 600] {
                let r = Rig()
                r.lock.screen(locked: true)
                r.advance(wait)
                r.system.desktop = reading
                r.lock.lock()
                XCTAssertEqual(r.input.starts, 0, "\(reading) after \(wait) s")
            }
        }
        let r = Rig()
        r.lock.session(active: false)
        r.advance(60)
        r.system.desktop = clear
        r.lock.lock()
        XCTAssertEqual(r.input.starts, 0)
        r.lock.session(active: true)
        r.advance(6)
        r.lock.lock()
        XCTAssertEqual(r.lock.phase, .locked, "a confirmed session return")
    }

    /// QA round 2's `ChangingReads`: the lock key with a missed unlock, 60 s, then readings that change
    /// during the request (clear then unreadable then unknown; the key only on one read, then clear a
    /// second later; the key on the last read; unknown throughout), direct and from a menu. Every one
    /// refused, the retry a second later too.
    func testReadingsThatChangeDuringARequestAreRefused() {
        let unreadable = DesktopReading(onConsole: nil, loginWindowFront: nil)
        let key = DesktopReading(onConsole: true, screenLockKey: true)
        let cases: [(String, [DesktopReading], Bool)] = [
            ("gap", [clear, clear, clear, unreadable, ambiguous], false),
            ("key-retry", [clear, clear, key, clear], true),
            ("live-key", [clear, clear, clear, clear, key], false),
            ("unknown", [ambiguous, ambiguous, ambiguous, ambiguous], false),
        ]
        for (name, reads, retry) in cases {
            for wait in [false, true] {
                let r = Rig(), s = ReadSequence()
                var e = Environment()
                e.isBusy = { r.busy }; e.monotonic = { r.monotonic }; e.uptime = { r.uptime }
                var work: (@MainActor () -> Void)?
                e.whenIdle = { work = $0 }
                let c = LockController(input: r.input, auth: r.auth, locator: r.locator, awake: r.awake, notice: r.notice, system: s,
                                       scheduler: r.timers.scheduler, environment: e)
                s.samples = [key]; c.screen(locked: true); r.advance(60)
                s.samples = reads; r.busy = wait; c.lock()
                if wait { r.advance(0.5); r.busy = false; work?(); work = nil }
                if retry { r.advance(1); s.samples = [clear]; c.lock() }
                XCTAssertEqual(r.input.starts, 0, "\(name) deferred \(wait)")
                XCTAssertFalse(c.isEngaged)
            }
        }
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
