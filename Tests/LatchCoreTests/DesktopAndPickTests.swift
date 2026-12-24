import CoreGraphics
import XCTest
@testable import LatchCore

/// The desktop tracker (QA L1, rounds 1 and 2) and which window is the prompt (L2, L3).
final class DesktopAndPickTests: XCTestCase {
    private let desk = DesktopReading(onConsole: true, screenLockKey: false, loginWindowFront: false)
    private let lockKey = DesktopReading(onConsole: true, screenLockKey: true, loginWindowFront: false)
    private let loginFront = DesktopReading(onConsole: true, screenLockKey: false, loginWindowFront: true)

    // MARK: Desktop

    func testActiveOnlyOnPositiveEvidence() {
        var t = DesktopTracker()
        XCTAssertEqual(t.read(desk, at: 0), .active)
        guard case .unknown = t.read(DesktopReading(onConsole: nil), at: 1) else { return XCTFail() }
    }

    func testAwayAndLockScreen() {
        var t = DesktopTracker()
        XCTAssertEqual(t.read(DesktopReading(onConsole: false), at: 0), .away)
        t = DesktopTracker()
        XCTAssertEqual(t.read(lockKey, at: 0), .screenLocked)
        t = DesktopTracker()
        XCTAssertEqual(t.read(loginFront, at: 0), .screenLocked)
    }

    /// QA round 2, `testMissedUnlockWhileEngaged`: "locked" delivered, "unlocked" missed, back on the
    /// desktop. Was: 120 of 120 ticks passed everything silently. Now Latch can't tell, says so (the
    /// controller keeps a message up), and never takes the absent key for "unlocked".
    func testAMissedUnlockNoticeIsUnknownNeverActive() {
        var t = DesktopTracker()
        t.screenLockedNotice(at: 0)
        XCTAssertEqual(t.read(desk, at: 1), .screenLocked, "within the grace")
        for s in stride(from: 6.0, through: 600, by: 60) {
            guard case .unknown = t.read(desk, at: s) else { return XCTFail("\(s) s: \(t.state)") }
        }
    }

    /// QA round 2, `testKeyDisappearsDuringLockScreen`: the key seen, then absent while the screen is
    /// still locked. Was: blocking resumed at 5 s. An absent key proves nothing.
    func testAnAbsentKeyIsntUnlocked() {
        var t = DesktopTracker()
        XCTAssertEqual(t.read(lockKey, at: 0), .screenLocked)
        XCTAssertEqual(t.read(desk, at: 2), .screenLocked)
        guard case .unknown = t.read(desk, at: 6) else { return XCTFail("\(t.state)") }
    }

    /// `loginwindow` in front means the lock screen; when it was the only sign, seeing it leave the
    /// front means the desktop is back without the "unlocked" notice.
    func testLoginWindowLeavingTheFrontMeansTheDesktopIsBack() {
        var t = DesktopTracker()
        XCTAssertEqual(t.read(loginFront, at: 1), .screenLocked)
        XCTAssertEqual(t.read(loginFront, at: 300), .screenLocked, "as long as it's in front")
        XCTAssertEqual(t.read(desk, at: 301), .active, "loginwindow, the only sign, left")
        XCTAssertFalse(t.inSpell)
    }

    func testUnknownFrontmostIsNoEvidence() {
        var t = DesktopTracker()
        XCTAssertEqual(t.read(loginFront, at: 0), .screenLocked)
        let noFront = DesktopReading(onConsole: true, screenLockKey: false, loginWindowFront: nil)
        XCTAssertEqual(t.read(noFront, at: 1), .screenLocked)
        guard case .unknown = t.read(noFront, at: 10) else { return XCTFail() }
    }

    /// QA round 3, `testLostFrontEvidence`: after a sleep, the session dictionary is unreadable while
    /// `loginwindow` is in front, then readable with no front app known. Was: blocking resumed. Now the
    /// first reading starts the spell and records `loginwindow`, and an unknown front app ends nothing.
    func testLoginWindowIsRecordedEvenWhenTheSessionIsUnreadable() {
        var t = DesktopTracker()
        guard case .unknown = t.read(DesktopReading(onConsole: nil, loginWindowFront: true), at: 0) else { return XCTFail() }
        XCTAssertTrue(t.inSpell)
        XCTAssertTrue(t.loginWindowSeen)
        let noFront = DesktopReading(onConsole: true, screenLockKey: false, loginWindowFront: nil)
        XCTAssertEqual(t.read(noFront, at: 1), .screenLocked)
        for s in stride(from: 6.0, through: 36, by: 1) {
            guard case .unknown = t.read(noFront, at: s) else { return XCTFail("\(s) s: \(t.state)") }
        }
        XCTAssertEqual(t.read(desk, at: 40), .active, "loginwindow seen to leave: back")
    }

    /// QA round 4, `testLoginWindowAndKey`: the key and `loginwindow` both seen, then the key gone and
    /// another app in front. Was (round 3): blocking resumed. Now `loginwindow` leaving counts only when
    /// it was the only sign; the key needs the unlocked notice, a session return or Block Again.
    func testWithTheKeySeenLoginWindowLeavingIsntEnough() {
        var t = DesktopTracker()
        let both = DesktopReading(onConsole: true, screenLockKey: true, loginWindowFront: true)
        for s in 0..<10 { XCTAssertEqual(t.read(both, at: TimeInterval(s)), .screenLocked) }
        XCTAssertTrue(t.loginWindowSeen && t.otherSignSeen)
        // The grace runs from the latest sign (9 s), so "can't tell" from 14 s (QA, 0.1.0).
        XCTAssertEqual(t.read(desk, at: 11), .screenLocked)
        for s in stride(from: 15.0, through: 41, by: 1) {
            guard case .unknown = t.read(desk, at: s) else { return XCTFail("\(s) s: \(t.state)") }
        }
        t.screenUnlockedNotice()
        XCTAssertEqual(t.read(desk, at: 42), .active)
    }

    /// QA round 4, `testKeyWithUnreadableConsole`: the key seen while the session can't be read. Was:
    /// lost, so blocking resumed. Now it is recorded first.
    func testTheKeyIsRecordedEvenWhenTheSessionIsUnreadable() {
        var t = DesktopTracker()
        guard case .unknown = t.read(DesktopReading(onConsole: nil, screenLockKey: true, loginWindowFront: nil), at: 0) else {
            return XCTFail()
        }
        XCTAssertTrue(t.inSpell && t.otherSignSeen)
        let noFront = DesktopReading(onConsole: true, loginWindowFront: nil)
        for s in stride(from: 6.0, through: 36, by: 1) {
            guard case .unknown = t.read(noFront, at: s) else { return XCTFail("\(s) s: \(t.state)") }
        }
        t.confirmDesktop()   // Block Again
        XCTAssertEqual(t.read(desk, at: 37), .active)
    }

    /// QA round 4, `testNewLockedNoticeWhileLoginWindowLeaves`: a fresh "locked" notice as
    /// `loginwindow` leaves the front. Was: blocking on the lock screen. Now the notice holds the pause.
    func testALockedNoticeMakesLoginWindowLeavingNotEnough() {
        var t = DesktopTracker()
        XCTAssertEqual(t.read(loginFront, at: 0), .screenLocked)
        t.screenLockedNotice(at: 1)
        XCTAssertEqual(t.read(desk, at: 2), .screenLocked)
        guard case .unknown = t.read(desk, at: 30) else { return XCTFail("\(t.state)") }
        t.sessionNotice(active: true, at: 31)
        XCTAssertEqual(t.read(desk, at: 32), .active)
    }

    func testNotificationsEndASpell() {
        var t = DesktopTracker()
        t.screenLockedNotice(at: 0)
        _ = t.read(desk, at: 10)
        t.screenUnlockedNotice()
        XCTAssertEqual(t.read(desk, at: 11), .active)
        t.sessionNotice(active: false, at: 20)
        XCTAssertEqual(t.read(desk, at: 21), .away, "a lagging 'on console' doesn't undo the switch")
        t.sessionNotice(active: true, at: 30)
        XCTAssertEqual(t.read(desk, at: 31), .active)
    }

    /// The person confirms from the menu; but a positive sign of the lock screen still wins.
    func testConfirmingEndsASpellButNotTheLockScreen() {
        var t = DesktopTracker()
        t.screenLockedNotice(at: 0)
        guard case .unknown = t.read(desk, at: 10) else { return XCTFail() }
        t.confirmDesktop()
        XCTAssertEqual(t.read(desk, at: 11), .active)
        t.confirmDesktop()
        XCTAssertEqual(t.read(lockKey, at: 12), .screenLocked)
    }

    // MARK: Prompt window

    private let main = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    private let small = CGRect(x: 1920, y: 0, width: 640, height: 480)
    private let dialog = CGRect(x: 250, y: 250, width: 450, height: 350)

    func testPlausibilityUsesTheDialogsOwnDisplay() {
        XCTAssertTrue(PromptProcess.isPlausibleWindow(dialog, screens: [main]))
        XCTAssertTrue(PromptProcess.isPlausibleWindow(dialog, screens: [main, small]))
        XCTAssertFalse(PromptProcess.isPlausibleWindow(CGRect(x: 1950, y: 20, width: 500, height: 400), screens: [main, small]),
                       "half the small display")
        XCTAssertFalse(PromptProcess.isPlausibleWindow(dialog.offsetBy(dx: 5000, dy: 0), screens: [main, small]), "on no display")
        // macOS 27.2: coreautha's window, 260 × 257 then 260 × 317.
        XCTAssertTrue(PromptProcess.isPlausibleWindow(CGRect(x: 898, y: 298, width: 260, height: 317), screens: [main]))
    }

    private func w(_ n: Int, _ pid: Int32, _ r: CGRect, prompt: Bool, alpha: Double = 1, before: Bool = false) -> WindowInfo {
        WindowInfo(number: n, pid: pid, bounds: r, alpha: alpha, isPromptProcess: prompt, existedBefore: before)
    }

    func testTwoPromptWindowsAreAmbiguous() {
        let pick = PromptPick.choose([w(1, 50, dialog, prompt: true), w(2, 50, dialog.offsetBy(dx: 600, dy: 0), prompt: true)],
                                     screens: [main])
        XCTAssertEqual(pick, .ambiguous(count: 2))
        XCTAssertTrue(pick.routing(validUntil: 9).isEmpty)
    }

    /// QA round 2, `testPreexistingWindowAndFocusMismatch`: a system authentication window that was
    /// already on screen isn't this prompt.
    func testAWindowFromBeforeThePromptDoesntCount() {
        XCTAssertEqual(PromptPick.choose([w(82, 7, dialog, prompt: true, before: true)], screens: [main]), .none)
        let pick = PromptPick.choose([w(83, 7, dialog, prompt: true), w(82, 7, dialog, prompt: true, before: true)], screens: [main])
        guard case .found(let p, nil) = pick else { return XCTFail("\(pick)") }
        XCTAssertEqual(p.number, 83)
    }

    /// QA round 3, `testSameProcessOldWindowAndModifiedClicks`: an older window of the same process in
    /// front of the new prompt. Was: clicks passed, since the process matched. Now the window number
    /// counts: it covers the prompt, so no click route.
    func testASameProcessWindowInFrontStopsClicks() {
        let old = w(80, 7, dialog, prompt: true, before: true)
        let pick = PromptPick.choose([old, w(81, 7, dialog, prompt: true)], screens: [main])
        XCTAssertEqual(pick, .found(w(81, 7, dialog, prompt: true), occludedBy: old))
        XCTAssertTrue(pick.routing(validUntil: 9).isEmpty)
    }

    func testOneWindowGivesAClickRoute() {
        let pick = PromptPick.choose([w(1, 7, CGRect(x: 0, y: 0, width: 1920, height: 25), prompt: false), w(2, 50, dialog, prompt: true)],
                                     screens: [main])
        XCTAssertEqual(pick.routing(validUntil: 9), PromptRouting(window: dialog, pid: 50, windowNumber: 2, validUntil: 9))
    }

    func testAWindowInFrontOfThePromptStopsClicks() {
        let cover = w(1, 99, dialog.insetBy(dx: 100, dy: 100), prompt: false)
        let pick = PromptPick.choose([cover, w(2, 50, dialog, prompt: true)], screens: [main])
        XCTAssertEqual(pick, .found(w(2, 50, dialog, prompt: true), occludedBy: cover))
        XCTAssertNil(pick.routing(validUntil: 9).window)
        guard case .found(_, nil) = PromptPick.choose([w(3, 99, dialog, prompt: false, alpha: 0), w(2, 50, dialog, prompt: true)],
                                                      screens: [main]) else { return XCTFail("an invisible window") }
        // The prompt's own process, another window: it covers too (QA L3, round 3).
        let own = w(4, 50, dialog.insetBy(dx: 10, dy: 10), prompt: false)
        XCTAssertEqual(PromptPick.choose([own, w(2, 50, dialog, prompt: true)], screens: [main]),
                       .found(w(2, 50, dialog, prompt: true), occludedBy: own))
    }

    func testFullScreenAndTinyPromptProcessWindowsAreIgnored() {
        let pick = PromptPick.choose([w(1, 50, main, prompt: true), w(2, 50, CGRect(x: 0, y: 0, width: 10, height: 10), prompt: true)],
                                     screens: [main])
        XCTAssertEqual(pick, .none)
    }

    /// At the moment of a click: the topmost visible window under the point must be the prompt's own
    /// window, not just one of its process's.
    func testTheWindowUnderTheClickDecides() {
        let windows = [w(1, 99, CGRect(x: 600, y: 300, width: 50, height: 50), prompt: false),
                       w(5, 50, CGRect(x: 600, y: 500, width: 50, height: 50), prompt: true),
                       w(2, 99, dialog, prompt: false, alpha: 0),
                       w(3, 50, dialog, prompt: true),
                       w(4, 12, main, prompt: false)]
        XCTAssertTrue(PromptPick.isPromptWindow(at: CGPoint(x: 300, y: 300), in: windows, promptWindow: 3), "invisible window ignored")
        XCTAssertFalse(PromptPick.isPromptWindow(at: CGPoint(x: 620, y: 320), in: windows, promptWindow: 3), "covered there")
        XCTAssertFalse(PromptPick.isPromptWindow(at: CGPoint(x: 620, y: 520), in: windows, promptWindow: 3), "the same process's other window")
        XCTAssertFalse(PromptPick.isPromptWindow(at: CGPoint(x: 1500, y: 900), in: windows, promptWindow: 3), "outside the prompt")
        XCTAssertFalse(PromptPick.isPromptWindow(at: CGPoint(x: 300, y: 300), in: [], promptWindow: 3), "gone")
    }
}
