import CoreGraphics
import Foundation
import LatchCore
import XCTest
@testable import Latch

/// QA round 1 (`qa/work/2026-12-24-latch/ReviewTests.swift`, at c525483): each reproduction, now
/// asserting the fixed behaviour. Stand-ins only: no tap, posted event, prompt, power assertion or window.
@MainActor
final class QARound1Tests: XCTestCase {
    private let rect = CGRect(x: 250, y: 250, width: 450, height: 350)

    // MARK: L1 · screen state

    /// Was: "Locked" shown and power held while a key and a click passed for four seconds.
    func testAMissedUnlockNoticeRefusesTheLockInsteadOfPretending() {
        let r = Rig()
        r.lock.screen(locked: true)
        r.advance(1)
        r.system.reading.screenLockKey = false   // back on the desktop; the "unlocked" notice was missed
        r.lock.lock()
        XCTAssertEqual(r.lock.phase, .unlocked)
        guard case .desktopNotConfirmed? = r.refused.last?.last else { return XCTFail("\(r.refused)") }
        XCTAssertTrue(r.notice.shown.isEmpty)
        XCTAssertFalse(r.awake.held)
        // Once macOS says it's unlocked, locking works and blocks.
        r.lock.screen(locked: false)
        r.lock.lock()
        XCTAssertEqual(r.lock.protection, .on)
        XCTAssertFalse(r.input.passes(InputEvent(kind: .keyDown)))
        XCTAssertFalse(r.input.passes(InputEvent(kind: .mouseDown)))
    }

    /// Was: with no session dictionary, a stale flag survived release, an hour, a new lock and 120
    /// ticks, saying Locked while passing everything.
    func testWithoutASessionDictionaryNothingClaimsALock() {
        let r = Rig()
        r.engage()
        r.system.reading = SessionReading()
        r.lock.screen(locked: true)
        XCTAssertEqual(r.input.mode, .passAll)
        guard case .paused = r.lock.protection else { return XCTFail("\(r.lock.protection)") }
        r.lock.quit()
        r.advance(3600)
        r.lock.lock()
        XCTAssertEqual(r.lock.phase, .unlocked, "refused: the desktop can't be confirmed")
        for _ in 0..<120 { r.advance(1); r.lock.watchdogTick() }
        XCTAssertFalse(r.awake.held)
    }

    /// Was: macOS locked, a dictionary without the private key, and after the grace period Latch
    /// blocked the lock screen again.
    func testTheMacOSLockScreenIsNeverBlocked() {
        let r = Rig()
        r.engage()
        r.lock.screen(locked: true)
        r.system.reading.screenLockKey = false   // this macOS doesn't report the key
        for _ in 0..<10 { r.advance(1); r.lock.watchdogTick() }
        XCTAssertEqual(r.input.mode, .passAll)
        XCTAssertTrue(r.input.passes(InputEvent(kind: .keyDown)))
        XCTAssertTrue(r.input.passes(InputEvent(kind: .mouseDown)))
        guard case .paused = r.lock.protection else { return XCTFail("\(r.lock.protection)") }
    }

    /// Was: a resignation undone by a stale "on console" read on the next tick, then success counted.
    func testASessionResignationIsntUndoneByAStaleRead() {
        let r = Rig()
        r.engage(prompt: true)
        r.lock.session(active: false)
        XCTAssertEqual(r.input.mode, .passAll)
        r.advance(1)
        r.lock.watchdogTick()   // the dictionary still says on console
        XCTAssertEqual(r.input.mode, .passAll)
        r.auth.answer(.success)
        XCTAssertEqual(r.lock.phase, .locked)
        XCTAssertTrue(r.released.isEmpty)
    }

    // MARK: A1 · late success

    /// Was: success delivered before the poll noticed the session had gone, and it counted.
    func testASuccessIsCheckedAgainstTheDesktopNow() {
        for cond in 0..<2 {
            let r = Rig()
            r.engage(prompt: true)
            if cond == 0 { r.system.reading.onConsole = false } else { r.system.reading.screenLockKey = true }
            r.auth.answer(.success)
            XCTAssertEqual(r.lock.phase, .locked, "cond \(cond)")
            XCTAssertTrue(r.released.isEmpty, "cond \(cond)")
        }
    }

    /// Was: success after 60 s, before the timeout's timer had run, unlocked (61.02 s).
    func testASuccessAfterThePromptsTimeIsIgnored() {
        let r = Rig()
        r.engage(prompt: true)
        r.advance(LockTiming.promptTimeout + 1)
        XCTAssertEqual(r.timers.live(LockTiming.promptTimeout).count, 1, "the timer hasn't run yet")
        r.auth.answer(.success)
        XCTAssertEqual(r.lock.phase, .locked)
        XCTAssertTrue(r.released.isEmpty)
        r.timers.fire(LockTiming.promptTimeout)
        XCTAssertTrue(r.released.isEmpty)
    }

    /// Was: an Esc captured before a session resignation, delivered after, started a prompt in
    /// pass-through, and its success counted.
    func testAnEscFromAnEarlierSessionStateIsDropped() {
        let r = Rig()
        r.engage()
        let before = r.input.generation
        r.lock.session(active: false)
        r.system.reading.onConsole = false
        r.input.press(.escape, capturedIn: before)
        XCTAssertEqual(r.auth.begins, 0)
        r.input.press(.escape)
        XCTAssertEqual(r.auth.begins, 0, "and none while the desktop isn't active")
        r.lock.unlockChosen()
        XCTAssertEqual(r.auth.begins, 0)
    }

    // MARK: L2 · a way out that isn't an unlock

    /// Was: 20 prompts, alternately unavailable and never found, and the owner stayed stranded.
    func testRepeatedUnusablePromptsHandOverToTheMacOSLockScreen() {
        let r = Rig()
        r.lockScreen.effect = { [unowned r] in r.system.reading.screenLockKey = true }
        r.engage()
        r.input.press(.escape)
        r.auth.answer(.unavailable(-1004))
        r.input.press(.escape)
        r.lock.routingTick()          // the prompt is never found
        r.timers.fire(LockTiming.promptTimeout)
        XCTAssertFalse(r.input.passes(InputEvent(kind: .keyDown, keyCode: 36)))
        r.input.press(.escape)
        r.auth.answer(.unavailable(-1004))
        XCTAssertEqual(r.lockScreen.asks, 1)
        assertFullyReleasedAfterHandOver(r)
    }

    private func assertFullyReleasedAfterHandOver(_ r: Rig, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(r.released, [.handedToLockScreen], file: file, line: line)
        XCTAssertEqual(r.lock.phase, .unlocked, file: file, line: line)
        XCTAssertFalse(r.input.installed, file: file, line: line)
        XCTAssertFalse(r.awake.held, file: file, line: line)
    }

    func testAHandOverIsBelievedOnlyWhenTheLockScreenIsSeen() {
        let r = Rig()
        r.engage()
        for _ in 1...3 { r.input.press(.escape); r.auth.answer(.unavailable(-1)) }
        XCTAssertEqual(r.lock.protection, .handingOver)
        XCTAssertEqual(r.lock.phase, .locked)
        XCTAssertFalse(r.input.passes(InputEvent(kind: .keyDown)), "still blocking while macOS is asked")
        r.input.press(.escape)
        XCTAssertEqual(r.auth.begins, 3, "no prompt meanwhile")
        // macOS never shows it: after the wait, stay locked and let the prompt be tried again.
        r.timers.fire(LockTiming.handOverTimeout)
        XCTAssertEqual(r.lock.phase, .locked)
        XCTAssertEqual(r.lock.protection, .checking, "blocking, said as 'Locking…' until checked")
        XCTAssertEqual(r.notice.shown.last, Strings.handOverFailedNotice)
        r.advance(LockController.quietAfterPrompt)
        r.timers.fire(LockTiming.coverageInterval)
        XCTAssertEqual(r.lock.protection, .on)
        r.input.press(.escape)
        XCTAssertEqual(r.auth.begins, 4)
    }

    func testAMissingLockScreenCallStaysLocked() {
        let r = Rig()
        r.lockScreen.available = false
        r.engage()
        for _ in 1...3 { r.input.press(.escape); r.auth.answer(.unavailable(-1)) }
        XCTAssertEqual(r.lock.phase, .locked)
        XCTAssertTrue(r.released.isEmpty)
        XCTAssertEqual(r.input.mode, .blockAll)
        r.advance(LockController.quietAfterPrompt)
        r.timers.fire(LockTiming.coverageInterval)
        XCTAssertEqual(r.lock.protection, .on)
    }

    func testCancelsAndWrongPasswordsNeverHandOver() {
        let r = Rig()
        r.engage()
        for i in 1...20 {
            r.input.press(.escape)
            r.auth.answer(i % 2 == 0 ? .cancelled : .failed)
        }
        XCTAssertEqual(r.lockScreen.asks, 0)
        XCTAssertEqual(r.lock.phase, .locked)
    }

    /// Was: the dialog moved out from under the pointer and it was never placed again.
    func testThePointerFollowsAMovedPrompt() {
        let r = Rig()
        r.engage(prompt: true)
        r.locator.current = PromptRouting(window: rect)
        r.lock.routingTick()
        r.locator.current = PromptRouting(window: rect.offsetBy(dx: 800, dy: 0))
        r.lock.routingTick()
        XCTAssertEqual(r.locator.moves, [rect, rect.offsetBy(dx: 800, dy: 0)])
        // A small shake (a rejected password) that keeps the pointer inside doesn't move it.
        r.locator.current = PromptRouting(window: rect.offsetBy(dx: 812, dy: 0))
        r.lock.routingTick()
        XCTAssertEqual(r.locator.moves.count, 2)
    }

    // MARK: L3 · stale routes

    /// Was: a click in a second qualifying window passed, and Return, a letter and a click passed at
    /// the old place until the next lookup.
    func testAGoneOrStalePromptStopsAtOnce() {
        let r = Rig()
        r.engage(prompt: true)
        r.locator.current = PromptRouting(keyboardToPrompt: true, window: rect)
        r.lock.routingTick()
        let events = [InputEvent(kind: .keyDown, keyCode: 36), InputEvent(kind: .keyDown, keyCode: 0),
                      InputEvent(kind: .mouseDown, location: CGPoint(x: rect.midX, y: rect.midY))]
        XCTAssertTrue(events.allSatisfy(r.input.passes))
        // In the tap, a sample older than its lifetime counts as nothing.
        let stale = r.input.routing!.current(atUptime: r.uptime + PromptRouting.lifetime + 1)
        XCTAssertFalse(events.contains { InputFilter.decide($0, mode: .prompt, routing: stale).pass })
        // And the next lookup that finds nothing removes it at once.
        r.locator.current = .none
        r.lock.routingTick()
        XCTAssertFalse(events.contains(where: r.input.passes))
    }

    // MARK: L4 · secure input after the lock

    /// Was: five polls only logged it.
    func testSecureInputAfterTheLockIsShownAndAClickUnlocks() {
        let r = Rig()
        r.engage()
        r.system.secure = .on(owner: "Safari", isPrompt: false)
        r.lock.watchdogTick()
        XCTAssertEqual(r.lock.protection, .typingLeaks(owner: "Safari"))
        XCTAssertEqual(r.notice.warning, Strings.typingLeaksNotice("Safari"))
        XCTAssertTrue(r.input.clickUnlocks)
        XCTAssertEqual(r.input.mode, .blockAll, "clicks still blocked")
        // Esc can't reach Latch now; a click asks for the prompt instead.
        XCTAssertEqual(InputFilter.decide(InputEvent(kind: .mouseDown), mode: .blockAll, clickUnlocks: true), .escape)
        r.input.press(.escape)
        XCTAssertEqual(r.auth.begins, 1)
        r.auth.answer(.cancelled)
        XCTAssertEqual(r.notice.warning, Strings.typingLeaksNotice("Safari"), "shown again after the prompt")
        // Secure input off again: checked (once the prompt's moment has passed), then locked as before.
        r.system.secure = .off
        r.lock.watchdogTick()
        XCTAssertEqual(r.lock.protection, .checking)
        XCTAssertNil(r.notice.warning)
        r.advance(LockController.quietAfterPrompt)
        r.timers.fire(LockTiming.coverageInterval)
        XCTAssertEqual(r.lock.protection, .on)
        XCTAssertNil(r.notice.warning)
        XCTAssertFalse(r.input.clickUnlocks)
    }

    func testThePromptsOwnSecureInputIsntALeak() {
        let r = Rig()
        r.engage()
        r.system.secure = .on(owner: "coreautha", isPrompt: true)
        r.lock.watchdogTick()
        XCTAssertEqual(r.lock.protection, .on)
    }

    // MARK: W1 · power, and cleanup

    /// Was: holds and nudges continued while switched out or at the lock screen.
    func testKeepAwakeOnlyWhileBlockingAndBalanced() {
        for i in 0..<100 {
            let r = Rig()
            r.engage(prompt: true)
            r.lock.session(active: false)
            XCTAssertFalse(r.awake.held)
            r.timers.fire(LockTiming.userActivityInterval)
            XCTAssertEqual(r.awake.nudges, 0, "no nudges while not blocking")
            r.advance(6)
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
            XCTAssertFalse(r.awake.held)
            XCTAssertTrue(r.timers.entries.allSatisfy(\.cancelled))
            XCTAssertEqual(r.released.count, 1)
        }
    }

    func testAKeepAwakeThatFailsDoesntStopTheLock() {
        let r = Rig()
        r.awake.holdSucceeds = false
        r.engage()
        XCTAssertEqual(r.lock.protection, .on)
        r.timers.fire(LockTiming.userActivityInterval)
        XCTAssertEqual(r.awake.nudges, 1, "the nudge retries what failed")
    }

    // MARK: D1 · one instance

    /// Was: two independent tap contexts; expiring one left the other blocking. Now a second Latch
    /// can't start at all.
    func testOnlyOneLatchAtATime() {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("latch-test-\(UUID().uuidString).lock").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let first = InstanceLock(), second = InstanceLock()
        XCTAssertTrue(first.acquire(path: path))
        XCTAssertFalse(second.acquire(path: path), "a second copy can't take it")
        first.release()
        XCTAssertTrue(second.acquire(path: path), "free once the first has gone")
        second.release()
    }

    // MARK: S1 · the shortcut

    /// Was: the tap swallowed the key-up, so the press after an unlock looked like a repeat.
    func testTheShortcutWorksForTwoLocksInARow() {
        let shortcuts = GlobalShortcutManager()
        var presses = 0
        shortcuts.onPress = { presses += 1 }
        shortcuts.keyEvent(released: false)     // ⌃⌥L: locks; its key-up never reaches Carbon
        shortcuts.resetPressState()             // the lock started (and again when it ends)
        shortcuts.keyEvent(released: false)     // the next ⌃⌥L after unlocking
        XCTAssertEqual(presses, 2)
        shortcuts.keyEvent(released: false)     // held: a repeat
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
        XCTAssertTrue(Strings.aboutCredits(.standard).contains("Apple Watch"))
    }

    func testTheLockedMenuLineIsHonest() {
        XCTAssertEqual(MenuBarController.statusLine(.on), Strings.lockedLine)
        for p: Protection in [.checking, .paused(.screenLocked), .paused(.away), .paused(.unknown("x")),
                              .typingLeaks(owner: "Safari"), .handingOver] {
            XCTAssertNotEqual(MenuBarController.statusLine(p), Strings.lockedLine, "\(p)")
        }
    }

    // MARK: L5 · served inside an alert

    /// Was: a nested loop inside a main-queue job served the watchdog's timer (11 beats) but never the
    /// queued Esc. Signals, heartbeats and prompt answers now go through the main run loop, which a
    /// nested loop serves.
    func testWorkGivenToTheMainRunLoopIsServedInsideANestedLoop() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                var served = false
                MainRunLoop.perform { served = true }
                // Stands in for NSAlert.runModal inside a main-queue job.
                RunLoop.main.run(until: Date().addingTimeInterval(0.3))
                XCTAssertTrue(served, "served while the outer main-queue job was still running")
                done.resume()
            }
        }
    }
}
