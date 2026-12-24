import CoreGraphics
import Foundation
import LatchCore
import XCTest
@testable import Latch

/// QA round 3's failing cases (`2026-12-24-qa-latch-r3`), now asserting the fixed behaviour. Every
/// stand-in is fake: no tap, no prompt, no event posted.
@MainActor
final class QARoundThreeTests: XCTestCase {
    private func tick(_ r: Rig, _ n: Int = 1) {
        for _ in 0..<n { r.advance(1); r.lock.watchdogTick() }
    }

    // MARK: L4 · every return goes through one revive-and-verify path

    /// `ResumeOrderTests.testOneChangeAtReturn`: a paused tap that macOS switched off, then the
    /// "unlocked" notice before the watchdog's tick. Was: `tapLost` with no revival (and a single failed
    /// list read did the same). Now each order revives and reads back, and blocking resumes.
    func testEveryOrderOfEventsAtAReturnResumesBlocking() {
        for scenario in ["notice first", "watchdog first", "list gap", "normal"] {
            let r = Rig()
            r.engage()
            r.lock.screen(locked: true)
            XCTAssertEqual(r.input.mode, .passAll, scenario)
            if scenario == "list gap" { r.input.nextReports = [nil] } else if scenario != "normal" { r.input.working = false }
            if scenario == "watchdog first" { r.lock.watchdogTick() }
            r.lock.screen(locked: false)
            r.timers.fire(LockTiming.verifyRetryInterval)
            r.lock.watchdogTick()
            XCTAssertTrue(r.released.isEmpty, scenario)
            XCTAssertEqual(r.input.mode, .blockAll, scenario)
            XCTAssertEqual(r.lock.protection, .on, scenario)
            XCTAssertEqual(r.auth.begins, 0, scenario)
        }
    }

    /// `testResumeBeforeWatchdogDropsRevivableTap`: the same through each way back: the notice, session
    /// active, Block Again and the watchdog. Was: three of four released with zero revivals.
    func testEveryWayBackRevivesThenVerifies() {
        for route in ["notice", "session", "confirm", "watchdog"] {
            let r = Rig()
            r.engage()
            switch route {
            case "session": r.lock.session(active: false)
            case "watchdog": r.system.desktop.loginWindowFront = true
            default: r.lock.screen(locked: true)
            }
            tick(r, 6)
            XCTAssertEqual(r.input.mode, .passAll, route)
            r.input.working = false
            switch route {
            case "notice": r.lock.screen(locked: false)
            case "session": r.lock.session(active: true)
            case "confirm": r.lock.lock()   // Block Again
            default: r.system.desktop.loginWindowFront = false
            }
            tick(r)
            XCTAssertEqual(r.input.revives, 1, route)
            XCTAssertEqual(r.input.mode, .blockAll, route)
            XCTAssertEqual(r.lock.protection, .on, route)
            XCTAssertTrue(r.released.isEmpty, route)
        }
    }

    /// `testMissingOneReadStopsAWorkingTap`: back from "can't tell", one list read missing. Was: a
    /// working tap stopped. Now it is read again and the lock stays.
    func testOneMissingReadDoesntEndTheLock() {
        let r = Rig()
        r.engage()
        r.system.desktop.onConsole = nil
        tick(r)
        XCTAssertNotNil(r.notice.warning)
        r.system.desktop.onConsole = true
        r.input.nextReports = [nil]
        tick(r)
        XCTAssertEqual(r.lock.protection, .verifying, "not said to be locked yet")
        r.timers.fire(LockTiming.verifyRetryInterval)
        XCTAssertEqual(r.lock.protection, .on)
        XCTAssertTrue(r.released.isEmpty)
        XCTAssertTrue(r.input.installed)
    }

    /// A return that never reads back whole still ends the lock, after its tries, as `tapLost`.
    func testAReturnThatNeverReadsBackEndsTheLock() {
        let r = Rig()
        r.engage()
        r.lock.screen(locked: true)
        r.input.report = TapReport(enabled: true, coverage: Coverage(keyboard: false, mouse: true))
        r.lock.screen(locked: false)
        XCTAssertTrue(r.released.isEmpty)
        r.retryReads()
        XCTAssertEqual(r.released, [.tapLost])
        XCTAssertFalse(r.input.installed)
        XCTAssertEqual(r.auth.begins, 0)
    }

    /// A pause during the check stops it: nothing more is read, and the next return checks afresh.
    func testAPauseDuringTheCheckStopsIt() {
        let r = Rig()
        r.engage()
        r.lock.screen(locked: true)
        r.input.report = nil
        r.lock.screen(locked: false)
        r.lock.screen(locked: true)
        let reads = r.input.inspections
        r.retryReads()
        XCTAssertEqual(r.input.inspections, reads)
        XCTAssertTrue(r.released.isEmpty)
        XCTAssertEqual(r.lock.protection, .paused(.screenLocked))
        r.input.report = TapReport(enabled: true, coverage: .full)
        r.lock.screen(locked: false)
        XCTAssertEqual(r.lock.protection, .on)
    }

    /// `testAutomaticRevivalBetweenTicks`: the tap switched itself back on between ticks with only part
    /// of its mask. Was: never read back, "Locked" kept. Now the watchdog sees the revival and reads it.
    func testARevivalByTheTapItselfIsReadBack() {
        let r = Rig()
        r.engage()
        let reads = r.input.inspections
        r.input.revivals += 1
        r.input.report = TapReport(enabled: true, coverage: Coverage(keyboard: false, mouse: true))
        tick(r)
        XCTAssertEqual(r.input.inspections, reads + 1)
        XCTAssertEqual(r.lock.protection, .verifying)
        r.retryReads()
        XCTAssertEqual(r.released, [.tapLost])

        let s = Rig()
        s.engage()
        s.input.revivals += 1
        tick(s)
        XCTAssertEqual(s.lock.protection, .on, "read back whole: still locked")
        let after = s.input.inspections
        tick(s, 5)
        XCTAssertEqual(s.input.inspections, after, "each revival is read once")
    }

    // MARK: L4 · "Locked" only with a way to press Esc

    /// `testSecureOwnerWithNoLatchPrompt`: another authentication dialog (drawn by `coreautha`) holding
    /// secure input with no Latch prompt up. Was: "Locked" on every touch, no warning, no click route.
    /// Now any holder but Latch's own prompt gets the warning and the click fallback.
    func testAnAuthenticationDialogThatIsntOursIsALeak() {
        for isUI in [true, false] {
            let r = Rig()
            r.engage()
            r.system.secure = .on(owner: isUI ? "coreautha" : "other", isPrompt: isUI, pid: 7)
            for _ in 0..<5 {
                tick(r)
                r.input.press(.touched)
            }
            XCTAssertEqual(r.lock.protection, .typingLeaks(owner: isUI ? "coreautha" : "other"), "\(isUI)")
            XCTAssertTrue(r.input.clickUnlocks)
            XCTAssertNotNil(r.notice.warning)
            XCTAssertEqual(r.notice.shown, [Strings.lockedNotice], "only the one from before; none on touches")
            XCTAssertEqual(r.auth.begins, 0)
        }
    }

    /// `testUnavailableBypassesCheck`: "Couldn't show the unlock prompt · still locked" with the tap not
    /// working. Now said only when blocking is confirmed.
    func testUnavailableSaysStillLockedOnlyWhenItIs() {
        let r = Rig()
        r.engage(prompt: true)
        r.input.working = false
        r.auth.answer(.unavailable(-1004))
        XCTAssertFalse(r.notice.shown.contains(Strings.promptUnavailableNotice))

        let s = Rig()
        s.engage(prompt: true)
        s.auth.answer(.unavailable(-1004))
        XCTAssertEqual(s.notice.shown.last, Strings.promptUnavailableNotice)
    }

    /// Review: another dialog drawn by the prompt's own process holds secure input; a click opens
    /// Latch's prompt, which is then taken for the holder; the person cancels. No "Locked" while
    /// the dialog still hides Esc: the check runs again as the prompt ends.
    func testNoLockedMessageAfterAClickPromptWhileTheLeakRemains() {
        let r = Rig()
        r.engage()
        r.system.secure = .on(owner: "coreautha", isPrompt: true, pid: 7)
        tick(r)
        XCTAssertTrue(r.input.clickUnlocks)
        r.input.press(.escape)  // the click, turned into Esc
        r.locator.current = PromptRouting(window: CGRect(x: 898, y: 298, width: 260, height: 317), pid: 7, windowNumber: 81)
        r.lock.routingTick()
        tick(r)
        XCTAssertEqual(r.lock.protection, .on, "during the prompt it can't be told from ours")
        let shown = r.notice.shown.count
        r.auth.answer(.cancelled)
        XCTAssertEqual(r.notice.shown.count, shown, "no Locked message")
        XCTAssertEqual(r.lock.protection, .typingLeaks(owner: "coreautha"))
        XCTAssertTrue(r.input.clickUnlocks)
        XCTAssertNotNil(r.notice.warning)
    }

    /// Review: a revival while typing leaks ended the check at `.on` and switched the click fallback
    /// off. Secure input is decided again at the end of every check.
    func testACheckKeepsTheLeakAndTheClickFallback() {
        let r = Rig()
        r.engage()
        r.system.secure = .on(owner: "Terminal", isPrompt: false, pid: 9)
        tick(r)
        XCTAssertTrue(r.input.clickUnlocks)
        for _ in 0..<5 {
            r.input.revivals += 1
            tick(r)
            XCTAssertEqual(r.lock.protection, .typingLeaks(owner: "Terminal"))
            XCTAssertTrue(r.input.clickUnlocks)
        }
    }

    /// Review: a retry waiting over a sleep acted on the old desktop. Now the sleep stops it, and the
    /// watchdog starts a fresh check afterwards.
    func testASleepStopsTheCheckAndTheWatchdogStartsItAgain() {
        let r = Rig()
        r.input.nextReports = [nil]
        r.lock.lock()
        XCTAssertEqual(r.lock.protection, .verifying)
        r.lock.systemWillSleep()
        let reads = r.input.inspections
        r.timers.fire(LockTiming.verifyRetryInterval)
        XCTAssertEqual(r.input.inspections, reads, "nothing read after the sleep by the old check")
        tick(r)
        XCTAssertEqual(r.lock.protection, .on)
        XCTAssertTrue(r.released.isEmpty)
    }

    // MARK: L1 · the lock screen, through the controller

    /// `testLostFrontEvidence`: after a sleep, `loginwindow` in front with the session unreadable, then
    /// readable with no front app. Was: blocking resumed within 30 ticks. Now Latch can't tell: it
    /// doesn't block and says so.
    func testLoginWindowSeenWhileTheSessionIsUnreadableHoldsThePause() {
        let r = Rig()
        r.engage()
        r.lock.systemWillSleep()
        r.system.desktop = DesktopReading(onConsole: nil, loginWindowFront: true)
        tick(r)
        XCTAssertEqual(r.input.mode, .passAll)
        XCTAssertTrue(r.lock.tracker.inSpell)
        r.system.desktop = DesktopReading(onConsole: true, loginWindowFront: nil)
        tick(r, 30)
        XCTAssertEqual(r.input.mode, .passAll)
        XCTAssertEqual(r.notice.warning, Strings.pausedUnknownNotice)
        r.system.desktop = DesktopReading(onConsole: true, loginWindowFront: false)
        tick(r)
        XCTAssertEqual(r.input.mode, .blockAll, "loginwindow seen to leave")
        XCTAssertNil(r.notice.warning)
    }

    /// `testBothSignsTogether`, reversed by QA round 4 (`testLoginWindowAndKey`): with the key seen too,
    /// `loginwindow` leaving the front isn't enough; the unlocked notice ends the pause.
    func testBothSignsTogetherWaitForTheUnlockedNotice() {
        let r = Rig()
        r.engage()
        r.system.desktop = DesktopReading(onConsole: true, screenLockKey: true, loginWindowFront: true)
        tick(r, 10)
        XCTAssertEqual(r.input.mode, .passAll)
        XCTAssertTrue(r.lock.tracker.loginWindowSeen)
        r.system.desktop = DesktopReading(onConsole: true)
        tick(r, 30)
        XCTAssertEqual(r.input.mode, .passAll)
        XCTAssertEqual(r.notice.warning, Strings.pausedUnknownNotice)
        r.lock.screen(locked: false)
        XCTAssertEqual(r.input.mode, .blockAll)
        XCTAssertNil(r.notice.warning)
    }

    // MARK: L3 · the prompt's own window, plain clicks only

    func testTheRouteCarriesThePromptsWindowNumber() {
        let r = Rig()
        r.engage(prompt: true)
        let rect = CGRect(x: 898, y: 298, width: 260, height: 317)
        r.locator.current = PromptRouting(window: rect, pid: 7, windowNumber: 81)
        r.lock.routingTick()
        XCTAssertEqual(r.input.routing?.windowNumber, 81)
        let centre = CGPoint(x: rect.midX, y: rect.midY)
        XCTAssertTrue(r.input.passes(InputEvent(kind: .mouseDown, location: centre)))
        for e in [InputEvent(kind: .mouseDown, shift: true, location: centre), InputEvent(kind: .mouseDown, option: true, location: centre),
                  InputEvent(kind: .mouseDown, command: true, location: centre), InputEvent(kind: .mouseDown, control: true, location: centre)] {
            XCTAssertFalse(r.input.passes(e), "\(e)")
        }
        for key in UInt16(0)...127 { XCTAssertFalse(r.input.passes(InputEvent(kind: .keyDown, keyCode: key))) }
    }

    // MARK: One copy at a time

    func testOfTwoCopiesTheOneThatStartedFirstStays() {
        let early = Date(timeIntervalSince1970: 100), late = Date(timeIntervalSince1970: 200)
        XCTAssertTrue(InstanceLock.startedFirst((early, 900), than: (late, 100)))
        XCTAssertFalse(InstanceLock.startedFirst((late, 100), than: (early, 900)))
        XCTAssertTrue(InstanceLock.startedFirst((early, 100), than: (early, 900)), "a tie: the lower pid")
        XCTAssertFalse(InstanceLock.startedFirst((early, 900), than: (early, 100)))
        XCTAssertTrue(InstanceLock.startedFirst((nil, 100), than: (late, 900)), "no date: the pid")
        XCTAssertFalse(InstanceLock.olderCopyRunning(bundleID: "com.laldinsoft.latch.tests.none"))
    }
}
