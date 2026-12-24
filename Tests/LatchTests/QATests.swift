import CoreGraphics
import Foundation
import LatchCore
import XCTest
@testable import Latch

/// QA rounds 1 and 2: each reproduction that still applies after round 3's simplification, asserting
/// the fixed behaviour. The coverage probe and the hand-over are gone, and their cases with them.
/// Stand-ins only: no tap, posted event, prompt, power assertion or window.
@MainActor
final class QATests: XCTestCase {
    private let rect = CGRect(x: 250, y: 250, width: 450, height: 350)

    // MARK: L1 · screen state

    /// Round 1: "Locked" shown and power held while a key and a click passed.
    func testAMissedUnlockNoticeRefusesTheLockInsteadOfPretending() {
        let r = Rig()
        r.lock.screen(locked: true)
        r.advance(1)
        r.lock.lock()
        XCTAssertEqual(r.lock.phase, .unlocked)
        guard case .desktopNotConfirmed? = r.refused.last?.last else { return XCTFail("\(r.refused)") }
        XCTAssertTrue(r.notice.shown.isEmpty)
        XCTAssertFalse(r.awake.held)
        r.lock.screen(locked: false)
        r.lock.lock()
        XCTAssertEqual(r.lock.protection, .on)
        XCTAssertFalse(r.input.passes(InputEvent(kind: .keyDown)))
    }

    /// Round 2: sleep, "locked", "unlocked" missed, back on the desktop. Was 120 of 120 ticks passing
    /// silently. Now passing everything is said on screen and in the menu, and the person can choose
    /// Block Again.
    func testAMissedUnlockWhileLockedIsSaidAndCanBeEnded() {
        let r = Rig()
        r.engage()
        r.lock.systemWillSleep()
        r.lock.screen(locked: true)
        for _ in 1...120 { r.advance(1); r.lock.watchdogTick() }
        XCTAssertEqual(r.lock.protection, .paused(.unknown("Latch can't tell whether your desktop is back")))
        XCTAssertEqual(r.notice.warning, Strings.pausedUnknownNotice, "a message that stays")
        XCTAssertEqual(MenuBarController.statusLine(r.lock.protection), Strings.pausedUnknownLine)
        XCTAssertTrue(r.input.passes(InputEvent(kind: .keyDown)), "not blocking, and not claiming to")
        XCTAssertFalse(r.awake.held)
        r.lock.lock()                         // Block Again from the menu
        XCTAssertEqual(r.lock.protection, .on)
        XCTAssertNil(r.notice.warning)
        XCTAssertFalse(r.input.passes(InputEvent(kind: .keyDown)))
        XCTAssertTrue(r.released.isEmpty)
    }

    /// Round 2: with loginwindow seen in front, its leaving ends the pause at once, no notice needed.
    func testLoginWindowLeavingResumesTheLock() {
        let r = Rig()
        r.engage()
        r.system.desktop.loginWindowFront = true
        r.lock.watchdogTick()
        XCTAssertEqual(r.lock.protection, .paused(.screenLocked))
        XCTAssertTrue(r.input.passes(InputEvent(kind: .mouseDown)), "the lock screen gets clicks")
        for _ in 1...30 { r.advance(1); r.lock.watchdogTick() }
        XCTAssertEqual(r.lock.protection, .paused(.screenLocked), "still in front: still the lock screen")
        r.system.desktop.loginWindowFront = false
        r.lock.watchdogTick()
        XCTAssertEqual(r.lock.protection, .on)
    }

    /// Round 2: the key seen, then absent while macOS is still locked. Was: blocking resumed at 5 s.
    func testTheLockScreenIsNeverBlockedWhenTheKeyDisappears() {
        let r = Rig()
        r.engage()
        r.system.desktop.screenLockKey = true
        r.lock.screen(locked: true)
        r.system.desktop.screenLockKey = false
        for _ in 0..<30 { r.advance(1); r.lock.watchdogTick() }
        XCTAssertEqual(r.input.mode, .passAll)
        XCTAssertTrue(r.input.passes(InputEvent(kind: .mouseDown)))
    }

    /// Round 1: a resignation undone by a stale "on console" read, then success counted.
    func testASessionResignationIsntUndoneByAStaleRead() {
        let r = Rig()
        r.engage(prompt: true)
        r.lock.session(active: false)
        r.advance(1)
        r.lock.watchdogTick()
        XCTAssertEqual(r.input.mode, .passAll)
        r.auth.answer(.success)
        XCTAssertEqual(r.lock.phase, .locked)
    }

    // MARK: A1 · late success, old signals

    func testASuccessIsCheckedAgainstTheDesktopNow() {
        for cond in 0..<2 {
            let r = Rig()
            r.engage(prompt: true)
            if cond == 0 { r.system.desktop.onConsole = false } else { r.system.desktop.screenLockKey = true }
            r.auth.answer(.success)
            XCTAssertEqual(r.lock.phase, .locked, "cond \(cond)")
            XCTAssertTrue(r.released.isEmpty, "cond \(cond)")
        }
    }

    func testASuccessAfterThePromptsTimeIsIgnored() {
        let r = Rig()
        r.engage(prompt: true)
        r.advance(LockTiming.promptTimeout + 1)
        r.auth.answer(.success)
        XCTAssertEqual(r.lock.phase, .locked)
        XCTAssertTrue(r.released.isEmpty)
    }

    func testAnEscFromAnEarlierSessionStateIsDropped() {
        let r = Rig()
        r.engage()
        let before = r.input.generation
        r.lock.session(active: false)
        r.system.desktop.onConsole = false
        r.input.press(.escape, capturedIn: before)
        r.input.press(.escape)
        r.lock.unlockChosen()
        XCTAssertEqual(r.auth.begins, 0)
    }

    /// Round 2, `testReplayOldSignalAfterSleep`: was, an Esc from before a 1,000 s sleep opened a prompt.
    func testAnEscFromBeforeASleepIsDropped() {
        let r = Rig()
        r.engage()
        let before = r.input.generation
        r.lock.systemWillSleep()
        r.advance(1000)
        r.lock.watchdogTick()
        r.input.press(.escape, capturedIn: before)
        XCTAssertEqual(r.auth.begins, 0)
        r.input.press(.escape)
        XCTAssertEqual(r.auth.begins, 1, "a fresh Esc still works")
    }

    // MARK: L2 · a prompt that can't be shown

    /// Round 1: 20 prompts, alternately unavailable and never found. The hand-over is gone (round 3):
    /// the Mac stays locked, says so, and Esc always offers another prompt.
    func testAPromptThatNeverWorksStaysLockedAndSaysSo() {
        let r = Rig()
        r.engage()
        for i in 1...20 {
            r.input.press(.escape)
            if i % 2 == 0 { r.auth.answer(.unavailable(-1004)) } else {
                r.lock.routingTick()
                r.timers.fire(LockTiming.promptTimeout)
            }
            XCTAssertEqual(r.input.mode, .blockAll)
        }
        XCTAssertEqual(r.auth.begins, 20)
        XCTAssertTrue(r.released.isEmpty)
        XCTAssertEqual(r.notice.shown.filter { $0 == Strings.promptUnavailableNotice }.count, 10)
    }

    func testThePointerFollowsAMovedPrompt() {
        let r = Rig()
        r.engage(prompt: true)
        r.locator.current = PromptRouting(window: rect, pid: 50)
        r.lock.routingTick()
        r.locator.current = PromptRouting(window: rect.offsetBy(dx: 800, dy: 0), pid: 50)
        r.lock.routingTick()
        XCTAssertEqual(r.locator.moves, [rect, rect.offsetBy(dx: 800, dy: 0)])
        // A small shake (a rejected password) that keeps the pointer inside doesn't move it.
        r.locator.current = PromptRouting(window: rect.offsetBy(dx: 812, dy: 0), pid: 50)
        r.lock.routingTick()
        XCTAssertEqual(r.locator.moves.count, 2)
    }

    // MARK: L3 · stale routes

    /// Rounds 1 and 2: Return, a letter and a click passed at a dismissed prompt's old place until the
    /// next lookup (up to 400 ms). Now keys never pass, and a click passes only if the window under the
    /// pointer is the prompt's at that moment.
    func testADismissedPromptAdmitsNothing() {
        let r = Rig()
        r.engage(prompt: true)
        r.locator.current = PromptRouting(window: rect, pid: 50)
        r.lock.routingTick()
        let centre = CGPoint(x: rect.midX, y: rect.midY)
        XCTAssertTrue(r.input.passes(InputEvent(kind: .mouseDown, location: centre), onPrompt: true), "the live prompt gets its click")
        // The prompt has gone; the sample is still fresh.
        XCTAssertFalse(r.input.passes(InputEvent(kind: .mouseDown, location: centre), onPrompt: false))
        XCTAssertFalse(r.input.passes(InputEvent(kind: .keyDown, keyCode: 36)))
        XCTAssertFalse(r.input.passes(InputEvent(kind: .keyDown, keyCode: 0)))
    }

    // MARK: L4 · secure input after the lock

    func testSecureInputAfterTheLockIsShownAndAClickUnlocks() {
        let r = Rig()
        r.engage()
        r.system.secure = .on(owner: "Safari", isPrompt: false)
        r.lock.watchdogTick()
        XCTAssertEqual(r.lock.protection, .typingLeaks(owner: "Safari"))
        XCTAssertEqual(r.notice.warning, Strings.typingLeaksNotice("Safari"))
        XCTAssertTrue(r.input.clickUnlocks)
        XCTAssertEqual(r.input.mode, .blockAll, "clicks still blocked")
        r.input.press(.escape)
        XCTAssertEqual(r.auth.begins, 1)
        r.auth.answer(.cancelled)
        XCTAssertEqual(r.notice.warning, Strings.typingLeaksNotice("Safari"), "shown again after the prompt")
        r.system.secure = .off
        r.lock.watchdogTick()
        XCTAssertEqual(r.lock.protection, .on)
        XCTAssertNil(r.notice.warning)
        XCTAssertFalse(r.input.clickUnlocks)
    }

    /// Round 2, `testPromptHidesSecureWarning`, and round 3, `testDifferentOwnerDuringPrompt`: another
    /// app's secure input while the prompt is up went unreported for up to 59 s. It is reported at the
    /// next tick, and stays after the prompt ends; no "Locked" meanwhile.
    func testSecureInputDuringAPromptIsReportedAtOnce() {
        let r = Rig()
        r.engage(prompt: true)
        r.system.secure = .on(owner: "other", isPrompt: false)
        for _ in 0..<2 { r.advance(0.2); r.lock.routingTick() }   // the lookup, and one more
        XCTAssertEqual(r.notice.warning, Strings.typingLeaksLine("other"), "no 'click to unlock' while the prompt is up")
        XCTAssertEqual(MenuBarController.statusLine(r.lock.protection), Strings.typingLeaksLine("other"))
        let shown = r.notice.shown.count
        r.auth.answer(.cancelled)
        XCTAssertEqual(r.notice.shown.count, shown, "no Locked message")
        XCTAssertEqual(r.notice.warning, Strings.typingLeaksNotice("other"))
        XCTAssertTrue(r.input.clickUnlocks)
    }

    /// The exception is only for Latch's own prompt, matched at the current lookup (QA L4, rounds 3
    /// and 4). The 27.2 trial: the window found first, secure input on seconds later, same process.
    func testThePromptsOwnSecureInputIsntALeak() {
        let r = Rig()
        r.engage(prompt: true)
        r.locator.current = PromptRouting(window: CGRect(x: 898, y: 298, width: 260, height: 317), pid: 7, windowNumber: 81)
        r.lock.routingTick()
        r.advance(10)
        r.system.secure = .on(owner: "coreautha", isPrompt: true, pid: 7)
        for _ in 0..<10 { r.advance(0.2); r.lock.routingTick() }
        r.lock.watchdogTick()
        XCTAssertEqual(r.lock.protection, .on)
        XCTAssertNil(r.notice.warning, "never a flash on an ordinary prompt")
        // Another authentication process holding it during our prompt isn't ours.
        r.system.secure = .on(owner: "SecurityAgent", isPrompt: true, pid: 8)
        r.advance(0.2); r.lock.routingTick()
        XCTAssertEqual(r.lock.protection, .on, "one more lookup first")
        r.advance(0.2); r.lock.routingTick()
        XCTAssertEqual(r.lock.protection, .typingLeaks(owner: "SecurityAgent"))
    }

    // MARK: W1 · power, and cleanup

    func testKeepAwakeOnlyWhileBlockingAndBalanced() {
        for i in 0..<100 {
            let r = Rig()
            r.engage(prompt: true)
            r.lock.session(active: false)
            XCTAssertFalse(r.awake.held)
            r.timers.fire(LockTiming.userActivityInterval)
            XCTAssertEqual(r.awake.nudges, 0, "no nudges while not blocking")
            r.lock.session(active: true)
            XCTAssertTrue(r.awake.held)
            r.input.press(.escape)
            switch i % 5 {
            case 0: r.lock.quit()
            case 1: r.lock.debugDeadline()
            case 2: r.system.hasAccessibility = false; r.lock.watchdogTick()
            case 3: r.input.working = false; r.input.reviveSucceeds = false; r.lock.watchdogTick()
            default: r.auth.answer(.success)
            }
            r.lock.quit()
            r.auth.answer(.success, prompt: 1)
            XCTAssertEqual(r.awake.holds, 2)
            XCTAssertEqual(r.awake.releases, 2)
            XCTAssertTrue(r.timers.entries.allSatisfy(\.cancelled))
            XCTAssertEqual(r.released.count, 1)
        }
    }

    // MARK: D1 · one instance

    func testOnlyOneLatchAtATime() {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("latch-test-\(UUID().uuidString)/instance.lock").path
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        let first = InstanceLock(), second = InstanceLock()
        XCTAssertEqual(first.acquire(path: path), .acquired, "the folder is created")
        XCTAssertEqual(second.acquire(path: path), .heldElsewhere)
        first.release()
        XCTAssertEqual(second.acquire(path: path), .acquired)
        second.release()
        XCTAssertEqual(InstanceLock().acquire(path: "/nonexistent-root-dir/x/instance.lock"), .failed(ENOENT),
                       "an error isn't mistaken for another copy")
    }

    func testTheInstanceLockLivesInApplicationSupport() {
        XCTAssertTrue(InstanceLock.defaultPath.contains("/Library/Application Support/com.laldinsoft.latch/"))
    }

    // MARK: S1 · the shortcut

    func testTheShortcutWorksForTwoLocksInARow() {
        let shortcuts = GlobalShortcutManager()
        var presses = 0
        shortcuts.onPress = { presses += 1 }
        shortcuts.keyEvent(released: false)
        shortcuts.resetPressState()
        shortcuts.keyEvent(released: false)
        XCTAssertEqual(presses, 2)
        shortcuts.keyEvent(released: false)
        XCTAssertEqual(presses, 2)
        shortcuts.keyEvent(released: true)
        shortcuts.keyEvent(released: false)
        XCTAssertEqual(presses, 3)
    }

    func testWithoutTheShortcutTheTextPointsAtTheMenu() {
        XCTAssertFalse(Strings.tooltipNoShortcut.contains("Control"))
        XCTAssertFalse(Strings.aboutCredits(nil).contains("Control"))
        XCTAssertTrue(Strings.aboutCredits(.standard).contains("Control–Option–L"))
    }

    // MARK: R1 · words

    func testTheWordsNameEveryWayMacOSMayOffer() {
        XCTAssertTrue(Strings.unlockHint.contains("Touch ID, Apple Watch or your password"))
    }

    func testTheLockedMenuLineIsHonest() {
        XCTAssertEqual(MenuBarController.statusLine(.on), Strings.lockedLine)
        for p: Protection in [.paused(.screenLocked), .paused(.away), .paused(.unknown("x")), .typingLeaks(owner: "Safari")] {
            XCTAssertNotEqual(MenuBarController.statusLine(p), Strings.lockedLine, "\(p)")
        }
    }

    // MARK: L5 · served inside an alert

    func testWorkGivenToTheMainRunLoopIsServedInsideANestedLoop() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                var served = false
                MainRunLoop.perform { served = true }
                RunLoop.main.run(until: Date().addingTimeInterval(0.3))
                XCTAssertTrue(served, "served while the outer main-queue job was still running")
                done.resume()
            }
        }
    }
}
