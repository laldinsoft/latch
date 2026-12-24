import CoreGraphics
import XCTest
@testable import LatchCore

/// QA L1 (desktop state) and L2/L3 (which window is the prompt).
final class DesktopAndPickTests: XCTestCase {
    private let t0: TimeInterval = 1_000

    private func evidence(onConsole: Bool? = true, loginDone: Bool? = true, key: Bool? = false, seen: Bool = false,
                          screen: ScreenNotice? = nil, session: SessionNotice? = nil, at: TimeInterval = 0) -> DesktopEvidence {
        DesktopEvidence(onConsole: onConsole, loginDone: loginDone, screenLockKey: key, screenLockKeySeen: seen,
                        screenNotice: screen, sessionNotice: session, now: t0 + at)
    }

    // MARK: Desktop

    func testActiveOnlyOnPositiveEvidence() {
        XCTAssertEqual(Desktop.state(evidence()), .active)
        for missing in [evidence(onConsole: nil), evidence(loginDone: nil), evidence(key: nil)] {
            guard case .unknown = Desktop.state(missing) else { return XCTFail("\(missing)") }
        }
    }

    func testAwayAndLoginWindowAndLockScreen() {
        XCTAssertEqual(Desktop.state(evidence(onConsole: false)), .away)
        XCTAssertEqual(Desktop.state(evidence(loginDone: false)), .screenLocked)
        XCTAssertEqual(Desktop.state(evidence(key: true)), .screenLocked)
    }

    /// QA L1, reproduction 1: "locked" delivered, "unlocked" missed, a lock asked for a second later.
    /// Without having seen the key on this macOS, Latch can't tell: unknown, so it won't claim a lock.
    func testAMissedUnlockNoticeIsUnknownUntilTheKeyIsTrusted() {
        let locked = ScreenNotice.locked(t0)
        XCTAssertEqual(Desktop.state(evidence(screen: locked, at: 1)), .screenLocked, "within the lag")
        guard case .unknown = Desktop.state(evidence(screen: locked, at: 6)) else { return XCTFail() }
        XCTAssertEqual(Desktop.state(evidence(seen: true, screen: locked, at: 6)), .active,
                       "the key works on this Mac and says unlocked: the notice was missed")
        XCTAssertEqual(Desktop.state(evidence(screen: .unlocked(t0 + 3), at: 6)), .active)
    }

    /// QA L1, reproduction 3: macOS locked, and a dictionary without the private key. Never blocked.
    func testTheLockScreenIsNeverTakenForTheDesktopWithoutTheKey() {
        let locked = ScreenNotice.locked(t0)
        for at in [0.0, 6, 60, 3600] {
            XCTAssertNotEqual(Desktop.state(evidence(key: false, screen: locked, at: at)), .active, "\(at) s")
        }
    }

    /// QA L1, reproduction 4: a session resignation isn't undone by a dictionary that still says
    /// "on console" a moment later; after the lag the documented key decides.
    func testASessionResignationOutweighsALaggingDictionary() {
        let resigned = SessionNotice(active: false, at: t0)
        XCTAssertEqual(Desktop.state(evidence(onConsole: true, session: resigned, at: 1)), .away)
        XCTAssertEqual(Desktop.state(evidence(onConsole: true, session: resigned, at: 6)), .active)
        XCTAssertEqual(Desktop.state(evidence(onConsole: false, session: resigned, at: 60)), .away)
    }

    // MARK: Prompt window

    private let main = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    private let small = CGRect(x: 1920, y: 0, width: 640, height: 480)
    private let dialog = CGRect(x: 250, y: 250, width: 450, height: 350)

    /// QA L2, reproduction 2: adding a small second display no longer disqualifies a dialog on the main one.
    func testPlausibilityUsesTheDialogsOwnDisplay() {
        XCTAssertTrue(PromptProcess.isPlausibleWindow(dialog, screens: [main]))
        XCTAssertTrue(PromptProcess.isPlausibleWindow(dialog, screens: [main, small]))
        XCTAssertFalse(PromptProcess.isPlausibleWindow(CGRect(x: 1950, y: 20, width: 500, height: 400), screens: [main, small]),
                       "half the small display")
        XCTAssertFalse(PromptProcess.isPlausibleWindow(dialog.offsetBy(dx: 5000, dy: 0), screens: [main, small]), "on no display")
        // macOS 27.2: coreautha's window, 260 × 257 then 260 × 317.
        XCTAssertTrue(PromptProcess.isPlausibleWindow(CGRect(x: 898, y: 298, width: 260, height: 317), screens: [main]))
    }

    private func w(_ n: Int, _ pid: Int32, _ r: CGRect, prompt: Bool, alpha: Double = 1) -> WindowInfo {
        WindowInfo(number: n, pid: pid, bounds: r, alpha: alpha, isPromptProcess: prompt)
    }

    /// QA L3, reproduction: two qualifying windows. Neither gets clicks or keys.
    func testTwoPromptWindowsAreAmbiguous() {
        let pick = PromptPick.choose([w(1, 50, dialog, prompt: true), w(2, 50, dialog.offsetBy(dx: 600, dy: 0), prompt: true)],
                                     screens: [main])
        XCTAssertEqual(pick, .ambiguous(count: 2))
        XCTAssertEqual(pick.routing(frontmostPID: 50, secureInputPID: 50, validUntil: 9).isEmpty, true)
    }

    func testOneWindowGetsClicksAndTheKeyboardOnlyWhenItsProcessHasFocus() {
        let pick = PromptPick.choose([w(1, 7, CGRect(x: 0, y: 0, width: 1920, height: 25), prompt: false), w(2, 50, dialog, prompt: true)],
                                     screens: [main])
        guard case .found(let p, nil) = pick else { return XCTFail("\(pick)") }
        XCTAssertEqual(p.bounds, dialog)
        XCTAssertEqual(pick.routing(frontmostPID: 50, secureInputPID: nil, validUntil: 9),
                       PromptRouting(keyboardToPrompt: true, window: dialog, validUntil: 9))
        XCTAssertEqual(pick.routing(frontmostPID: 99, secureInputPID: 50, validUntil: 9).keyboardToPrompt, true, "secure input")
        XCTAssertEqual(pick.routing(frontmostPID: 99, secureInputPID: nil, validUntil: 9).keyboardToPrompt, false)
    }

    func testAWindowInFrontOfThePromptStopsClicksButNotTyping() {
        let cover = w(1, 99, dialog.insetBy(dx: 100, dy: 100), prompt: false)
        let pick = PromptPick.choose([cover, w(2, 50, dialog, prompt: true)], screens: [main])
        XCTAssertEqual(pick, .found(w(2, 50, dialog, prompt: true), occludedBy: cover))
        let r = pick.routing(frontmostPID: 50, secureInputPID: nil, validUntil: 9)
        XCTAssertNil(r.window)
        XCTAssertTrue(r.keyboardToPrompt)
        // Behind it, invisible, or the prompt's own: no effect.
        for harmless in [w(3, 99, dialog, prompt: false, alpha: 0), w(4, 50, dialog.insetBy(dx: 10, dy: 10), prompt: false)] {
            guard case .found(_, nil) = PromptPick.choose([harmless, w(2, 50, dialog, prompt: true)], screens: [main]) else {
                return XCTFail("\(harmless)")
            }
        }
        guard case .found(_, nil) = PromptPick.choose([w(2, 50, dialog, prompt: true), cover], screens: [main]) else { return XCTFail() }
    }

    func testFullScreenAndTinyPromptProcessWindowsAreIgnored() {
        let pick = PromptPick.choose([w(1, 50, main, prompt: true), w(2, 50, CGRect(x: 0, y: 0, width: 10, height: 10), prompt: true)],
                                     screens: [main])
        XCTAssertEqual(pick, .none)
    }
}
