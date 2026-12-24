import CoreGraphics
import Foundation
import LatchCore
import XCTest
@testable import Latch

/// QA round 5's two notes (`2026-12-24-qa-latch-r5`), asserting the fixed behaviour. All stand-ins.
@MainActor
final class PreReleaseTests: XCTestCase {
    private func tick(_ r: Rig, _ n: Int = 1) {
        for _ in 0..<n { r.advance(1); r.lock.watchdogTick() }
    }

    /// The key and `loginwindow` seen, the "unlocked" notice missed, while unlocked. A lock request is
    /// no proof the desktop is back (0.1.0, round 3): refused at 6, 60 and 120 s, with the alert that
    /// says how to clear it; then locking and unlocking with macOS (its "unlocked" notice) clears it,
    /// and Lock works.
    func testAfterAMissedUnlockedNoticeLockIsRefusedUntilMacOSUnlocks() {
        for wait in [6, 60, 120] {
            let r = Rig()
            r.lock.screen(locked: true)
            r.system.desktop = DesktopReading(onConsole: true, screenLockKey: true, loginWindowFront: true)
            r.lock.refreshDesktop()
            r.system.desktop = DesktopReading(onConsole: true, screenLockKey: false, loginWindowFront: false)
            r.advance(TimeInterval(wait))
            r.lock.refreshDesktop()
            guard case .unknown = r.lock.desktop else { return XCTFail("\(wait) s: \(r.lock.desktop)") }
            r.lock.lock()
            XCTAssertEqual(r.input.starts, 0, "\(wait) s")
            guard case .desktopUnknown? = r.refused.last?.last else { return XCTFail("\(wait) s: \(r.refused)") }
            XCTAssertTrue(Strings.refusedDesktopUnknown.contains("Control–Command–Q"))
            // What the alert says: lock with macOS (Control–Command–Q), unlock it, try again.
            r.lock.screen(locked: true)
            r.lock.screen(locked: false)
            r.lock.lock()
            XCTAssertEqual(r.lock.phase, .locked, "\(wait) s")
            XCTAssertEqual(r.lock.protection, .on)
            XCTAssertEqual(r.input.mode, .blockAll)
        }
    }

    /// The live checks: with the lock screen showing now, or the session unreadable, a request is
    /// refused, and ends nothing it shouldn't.
    func testALockRequestNeverConfirmsALiveLockScreen() {
        let live: [DesktopReading] = [
            DesktopReading(onConsole: true, screenLockKey: true, loginWindowFront: false),
            DesktopReading(onConsole: true, screenLockKey: false, loginWindowFront: true),
            DesktopReading(onConsole: false),
            DesktopReading(onConsole: nil),
        ]
        for reading in live {
            let r = Rig()
            r.lock.screen(locked: true)
            r.system.desktop = reading
            r.advance(60)
            r.lock.lock()
            XCTAssertEqual(r.refused.count, 1, "\(reading)")
            switch r.refused.first?.first {
            case .desktopNotConfirmed?, .desktopUnknown?: break
            default: XCTFail("\(String(describing: r.refused.first))")
            }
            XCTAssertFalse(r.lock.isEngaged)
            XCTAssertEqual(r.input.starts, 0)
        }
        // Within the first seconds of a "locked" notice, nothing is assumed either.
        let r = Rig()
        r.lock.screen(locked: true)
        r.advance(1)
        r.lock.lock()
        XCTAssertEqual(r.refused.count, 1)
    }

    /// Another app keeps secure input; a click opens Latch's prompt, which hides the warning. Was: the
    /// warning stayed hidden for the prompt's 59 s. Now it comes back at the second unmatched lookup.
    func testTheWarningComesBackDuringAPromptOpenedByTheClick() {
        let r = Rig()
        r.engage()
        r.system.secure = .on(owner: "Terminal", isPrompt: false, pid: 9)
        tick(r)
        XCTAssertTrue(r.notice.warningOnScreen)
        XCTAssertTrue(r.input.clickUnlocks)
        r.input.press(.escape)   // the click, turned into Esc: the prompt hides the panel
        XCTAssertFalse(r.notice.warningOnScreen)
        r.locator.current = PromptRouting(window: CGRect(x: 898, y: 298, width: 260, height: 317), pid: 7, windowNumber: 81)
        r.advance(0.2); r.lock.routingTick()
        XCTAssertFalse(r.notice.warningOnScreen, "one lookup's wait")
        r.advance(0.2); r.lock.routingTick()
        XCTAssertTrue(r.notice.warningOnScreen, "back at the second")
        XCTAssertEqual(r.notice.warning, Strings.typingLeaksLine("Terminal"), "without 'click to unlock' during the prompt")
        XCTAssertEqual(r.lock.protection, .typingLeaks(owner: "Terminal"))
        for _ in 0..<20 { r.advance(0.2); r.lock.routingTick() }
        XCTAssertTrue(r.notice.warningOnScreen)
    }
}
