import XCTest
@testable import LatchCore

final class LockMachineTests: XCTestCase {
    private func locked() -> LockMachine {
        var m = LockMachine()
        XCTAssertEqual(m.handle(.lockRequested(blockers: [])), .engage)
        return m
    }

    private func prompting() -> LockMachine {
        var m = locked()
        XCTAssertEqual(m.handle(.escapePressed), .showPrompt(attempt: 1))
        return m
    }

    func testFullCycle() {
        var m = LockMachine()
        XCTAssertEqual(m.phase, .unlocked)
        XCTAssertEqual(m.tapMode, .passAll)
        XCTAssertEqual(m.handle(.lockRequested(blockers: [])), .engage)
        XCTAssertEqual(m.phase, .locked)
        XCTAssertEqual(m.tapMode, .blockAll)
        XCTAssertEqual(m.handle(.escapePressed), .showPrompt(attempt: 1))
        XCTAssertEqual(m.phase, .authenticating(attempt: 1))
        XCTAssertEqual(m.tapMode, .prompt)
        XCTAssertEqual(m.handle(.authFinished(attempt: 1, .success)), .release(.authenticated))
        XCTAssertEqual(m.phase, .unlocked)
        XCTAssertFalse(m.isEngaged)
    }

    func testABlockedLockChangesNothing() {
        var m = LockMachine()
        let blockers: [LockBlocker] = [.noAccessibility, .secureInput(owner: "Terminal")]
        XCTAssertEqual(m.handle(.lockRequested(blockers: blockers)), .refuse(blockers))
        XCTAssertEqual(m.phase, .unlocked)
        XCTAssertEqual(m.handle(.lockRequested(blockers: [.cannotAuthenticate("no password")])),
                       .refuse([.cannotAuthenticate("no password")]))
        XCTAssertEqual(m.phase, .unlocked)
    }

    /// The brief's rule: cancel, failure, lockout, no Touch ID, any error → always back to locked.
    func testEveryOutcomeButSuccessStaysLocked() {
        for outcome: AuthOutcome in [.cancelled, .failed, .unavailable(LAErrorCode.notInteractive),
                                     .unavailable(LAErrorCode.biometryNotAvailable), .unavailable(0)] {
            var m = prompting()
            XCTAssertEqual(m.handle(.authFinished(attempt: 1, outcome)), .promptEnded(outcome), "\(outcome)")
            XCTAssertEqual(m.phase, .locked, "\(outcome)")
            XCTAssertEqual(m.tapMode, .blockAll)
            // And Esc offers a new prompt.
            XCTAssertEqual(m.handle(.escapePressed), .showPrompt(attempt: 2))
        }
    }

    func testAPromptLeftAloneTimesOutToLocked() {
        var m = prompting()
        XCTAssertEqual(m.handle(.promptTimedOut(attempt: 1, wasUsable: true)), .dismissPrompt(attempt: 1))
        XCTAssertEqual(m.phase, .locked)
        // The prompt's own cancel arrives afterwards: ignored.
        XCTAssertEqual(m.handle(.authFinished(attempt: 1, .cancelled)), .none)
        XCTAssertEqual(m.phase, .locked)
    }

    /// A success that arrives after Latch took the prompt down (timeout, Esc, sleep) is not an unlock:
    /// the person presses Esc again.
    func testALateSuccessForADismissedPromptIsIgnored() {
        for dismiss: LockEvent in [.promptTimedOut(attempt: 1, wasUsable: true), .escapePressed, .interrupted] {
            var m = prompting()
            XCTAssertEqual(m.handle(dismiss), .dismissPrompt(attempt: 1), "\(dismiss)")
            XCTAssertEqual(m.handle(.authFinished(attempt: 1, .success)), .none, "\(dismiss)")
            XCTAssertEqual(m.phase, .locked, "\(dismiss)")
        }
    }

    func testASuccessForAnEarlierPromptIsIgnored() {
        var m = prompting()
        _ = m.handle(.escapePressed)             // cancel prompt 1
        XCTAssertEqual(m.handle(.escapePressed), .showPrompt(attempt: 2))
        XCTAssertEqual(m.handle(.authFinished(attempt: 1, .success)), .none)
        XCTAssertEqual(m.phase, .authenticating(attempt: 2))
        XCTAssertEqual(m.handle(.promptTimedOut(attempt: 1, wasUsable: true)), .none, "an old prompt's timer")
        XCTAssertEqual(m.phase, .authenticating(attempt: 2))
        XCTAssertEqual(m.handle(.authFinished(attempt: 2, .success)), .release(.authenticated))
    }

    func testNothingButAPromptCanSayAuthenticated() {
        var m = locked()
        XCTAssertEqual(m.handle(.mustRelease(.authenticated)), .none)
        XCTAssertEqual(m.phase, .locked)
        XCTAssertEqual(m.handle(.authFinished(attempt: 0, .success)), .none, "no prompt is showing")
        XCTAssertEqual(m.handle(.authFinished(attempt: 1, .success)), .none)
        XCTAssertEqual(m.phase, .locked)
    }

    func testReleasesForOtherReasonsAreNamed() {
        for reason: UnlockReason in [.accessLost, .tapLost, .quitting, .debugDeadline] {
            var m = locked()
            XCTAssertEqual(m.handle(.mustRelease(reason)), .release(reason))
            XCTAssertEqual(m.phase, .unlocked)
            var p = prompting()
            XCTAssertEqual(p.handle(.mustRelease(reason)), .release(reason))
            XCTAssertEqual(p.phase, .unlocked)
        }
        var open = LockMachine()
        XCTAssertEqual(open.handle(.mustRelease(.quitting)), .none)
    }

    func testInterruptionsTakeThePromptDownAndStayLocked() {
        var m = prompting()
        XCTAssertEqual(m.handle(.interrupted), .dismissPrompt(attempt: 1))
        XCTAssertEqual(m.phase, .locked)
        XCTAssertEqual(m.handle(.interrupted), .none)
        XCTAssertEqual(m.phase, .locked)
    }

    func testTheMenuCantStartASecondPromptOrLockAgain() {
        var m = prompting()
        XCTAssertEqual(m.handle(.unlockChosen), .none)
        XCTAssertEqual(m.handle(.lockRequested(blockers: [])), .none)
        XCTAssertEqual(m.phase, .authenticating(attempt: 1))
        var l = locked()
        XCTAssertEqual(l.handle(.lockRequested(blockers: [])), .none)
        XCTAssertEqual(l.handle(.unlockChosen), .showPrompt(attempt: 1))
    }

    func testUnlockedIgnoresLockOnlyEvents() {
        var m = LockMachine()
        for e: LockEvent in [.escapePressed, .unlockChosen, .authFinished(attempt: 1, .success), .promptTimedOut(attempt: 1, wasUsable: true), .interrupted] {
            XCTAssertEqual(m.handle(e), .none, "\(e)")
            XCTAssertEqual(m.phase, .unlocked)
        }
    }

    /// Every event in every phase: only an `.authFinished(current, .success)` ever produces
    /// `.release(.authenticated)`.
    func testExhaustively() {
        let perAttempt: [LockEvent] = (1...5).flatMap { n -> [LockEvent] in
            [.authFinished(attempt: n, .success), .authFinished(attempt: n, .failed), .authFinished(attempt: n, .cancelled),
             .authFinished(attempt: n, .unavailable(-1004)), .promptTimedOut(attempt: n, wasUsable: true),
             .promptTimedOut(attempt: n, wasUsable: false)]
        }
        let events: [LockEvent] = perAttempt + [
            .lockRequested(blockers: []), .lockRequested(blockers: [.noAccessibility]), .escapePressed, .unlockChosen,
            .interrupted, .lockScreenConfirmed, .handOverFailed,
            .mustRelease(.authenticated), .mustRelease(.handedToLockScreen), .mustRelease(.accessLost),
            .mustRelease(.tapLost), .mustRelease(.quitting), .mustRelease(.debugDeadline), .mustRelease(.notCovered)
        ]
        // Every reachable state (prompts numbered up to 5), each with every event.
        var seen: Set<String> = []
        var queue = [LockMachine()]
        while let m = queue.popLast() {
            for e in events {
                var next = m
                let before = next.phase
                let action = next.handle(e)
                if action == .release(.authenticated) {
                    guard case .authenticating(let n) = before, e == .authFinished(attempt: n, .success) else {
                        return XCTFail("\(e) in \(before) unlocked")
                    }
                }
                // Only a confirmed lock screen, during a hand-over, may end the lock as handed over.
                if action == .release(.handedToLockScreen) {
                    XCTAssertTrue(m.handingOver && e == .lockScreenConfirmed, "\(e) in \(before) handed over")
                }
                if next.phase == .unlocked, before != .unlocked {
                    XCTAssertEqual(action.isRelease, true, "\(e) in \(before) left the lock without a release")
                }
                let key = "\(next.phase)/\(next.attempts)/\(next.unusablePrompts)/\(next.handingOver)"
                if next.attempts <= 5, seen.insert(key).inserted { queue.append(next) }
            }
        }
        XCTAssertTrue(seen.contains { $0.hasSuffix("/true") }, "the walk reached a hand-over")
    }

    // MARK: Hand-over to the macOS lock screen (QA L2)

    func testThreeUnusablePromptsInARowHandOver() {
        var m = locked()
        _ = m.handle(.escapePressed)
        XCTAssertEqual(m.handle(.authFinished(attempt: 1, .unavailable(-1004))), .promptEnded(.unavailable(-1004)))
        _ = m.handle(.escapePressed)
        XCTAssertEqual(m.handle(.promptTimedOut(attempt: 2, wasUsable: false)), .dismissPrompt(attempt: 2))
        _ = m.handle(.escapePressed)
        XCTAssertEqual(m.handle(.authFinished(attempt: 3, .unavailable(-10))), .handOver)
        XCTAssertTrue(m.handingOver)
        XCTAssertEqual(m.phase, .locked, "still locked until macOS's lock screen is confirmed")
        XCTAssertEqual(m.handle(.escapePressed), .none, "no prompt while handing over")
        XCTAssertEqual(m.handle(.mustRelease(.handedToLockScreen)), .none, "only the confirmation counts")
        XCTAssertEqual(m.handle(.lockScreenConfirmed), .release(.handedToLockScreen))
        XCTAssertEqual(m.phase, .unlocked)
    }

    func testAUsablePromptResetsTheCount() {
        for usable: LockEvent in [.authFinished(attempt: 2, .cancelled), .authFinished(attempt: 2, .failed),
                                  .promptTimedOut(attempt: 2, wasUsable: true)] {
            var m = locked()
            _ = m.handle(.escapePressed)
            _ = m.handle(.authFinished(attempt: 1, .unavailable(-1)))
            _ = m.handle(.escapePressed)
            _ = m.handle(usable)
            XCTAssertEqual(m.unusablePrompts, 0, "\(usable)")
            _ = m.handle(.escapePressed)
            _ = m.handle(.authFinished(attempt: 3, .unavailable(-1)))
            _ = m.handle(.escapePressed)
            XCTAssertNotEqual(m.handle(.authFinished(attempt: 4, .unavailable(-1))), .handOver, "\(usable)")
        }
    }

    func testAFailedHandOverStaysLockedAndAllowsPromptsAgain() {
        var m = locked()
        for n in 1...3 { _ = m.handle(.escapePressed); _ = m.handle(.authFinished(attempt: n, .unavailable(-1))) }
        XCTAssertTrue(m.handingOver)
        XCTAssertEqual(m.handle(.handOverFailed), .handOverFailed)
        XCTAssertFalse(m.handingOver)
        XCTAssertEqual(m.phase, .locked)
        XCTAssertEqual(m.handle(.lockScreenConfirmed), .none, "a late confirmation after giving up doesn't release")
        XCTAssertEqual(m.handle(.escapePressed), .showPrompt(attempt: 4))
    }

    func testUpdatesRelaunchOnlyWhileUnlocked() {
        XCTAssertTrue(UpdateTiming.mayRelaunch(.unlocked))
        XCTAssertFalse(UpdateTiming.mayRelaunch(.locked))
        XCTAssertFalse(UpdateTiming.mayRelaunch(.authenticating(attempt: 3)))
    }
}

private extension LockAction {
    var isRelease: Bool { if case .release = self { return true } else { return false } }
}
