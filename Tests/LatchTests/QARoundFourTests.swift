import CoreGraphics
import Foundation
import LatchCore
import XCTest
@testable import Latch

/// QA round 4's cases (`2026-12-24-qa-latch-r4`), asserting the fixed behaviour. All stand-ins.
@MainActor
final class QARoundFourTests: XCTestCase {
    private let box = CGRect(x: 20, y: 20, width: 260, height: 317)
    private let displays = [CGRect(x: 0, y: 0, width: 1600, height: 1000)]

    private func tick(_ r: Rig, _ n: Int = 1) {
        for _ in 0..<n { r.advance(1); r.lock.watchdogTick() }
    }

    private func lockedWithNoWayOut(_ r: Rig) -> Bool {
        MenuBarController.statusLine(r.lock.protection) == Strings.lockedLine && r.notice.warning == nil && !r.input.clickUnlocks
    }

    // MARK: P1 · a prompt Latch can't identify

    /// `testMissingAndAmbiguousPrompt`: Latch's prompt is window 81 (pid 7); another authentication
    /// process (pid 8) holds secure input. Its window missing, two candidates, an older window over
    /// ours, or ours alone. Was: up to 59 s of "Locked" with no warning. Now one more lookup, then the
    /// warning and the click fallback, whatever the windows.
    func testAHolderThatIsntTheFoundPromptIsALeakWithinTwoLookups() {
        let ours = WindowInfo(number: 81, pid: 7, bounds: box, isPromptProcess: true)
        let other = WindowInfo(number: 82, pid: 8, bounds: box, isPromptProcess: true)
        var older = other
        older.existedBefore = true
        for windows in [[], [other, ours], [older, ours], [ours]] {
            let r = Rig()
            r.engage(prompt: true)
            r.system.secure = .on(owner: "SecurityAgent", isPrompt: true, pid: 8)
            r.locator.current = PromptPick.choose(windows, screens: displays).routing(validUntil: .max)
            for _ in 0..<2 { r.advance(0.2); r.lock.routingTick() }
            XCTAssertFalse(lockedWithNoWayOut(r), "\(windows.map(\.number))")
            XCTAssertEqual(r.lock.protection, .typingLeaks(owner: "SecurityAgent"))
            XCTAssertNotNil(r.notice.warning)
            for _ in 1...59 {
                for _ in 0..<5 { r.advance(0.2); r.lock.routingTick() }
                r.lock.watchdogTick()
                XCTAssertFalse(lockedWithNoWayOut(r))
            }
            XCTAssertTrue(r.released.isEmpty)
        }
    }

    /// The window lookup missing once while our prompt holds secure input: one lookup's wait, no flash.
    func testOneMissedLookupOfOurPromptDoesntFlashAWarning() {
        let r = Rig()
        r.engage(prompt: true)
        let found = PromptRouting(window: box, pid: 7, windowNumber: 81)
        r.locator.current = found
        r.lock.routingTick()
        r.system.secure = .on(owner: "coreautha", isPrompt: true, pid: 7)
        r.locator.current = .none
        r.advance(0.2); r.lock.routingTick()
        r.locator.current = found
        r.advance(0.2); r.lock.routingTick()
        XCTAssertEqual(r.lock.protection, .on)
        XCTAssertNil(r.notice.warning)
    }

    // MARK: P3 · "Click to unlock" after the typing has stopped

    /// `testStaleClickWarningAfterTapRevival`: secure typing ends while the tap is being revived. Was:
    /// the warning stayed 120 ticks with the click fallback off. Now the check takes it down.
    func testTheLeakWarningGoesWhenACheckFindsTheTypingOver() {
        let r = Rig()
        r.engage()
        r.system.secure = .on(owner: "other", isPrompt: false, pid: 7)
        tick(r)
        XCTAssertTrue(r.input.clickUnlocks)
        r.input.revivals += 1
        r.system.secure = .off
        tick(r)
        XCTAssertEqual(r.lock.protection, .on)
        XCTAssertFalse(r.input.clickUnlocks)
        XCTAssertNil(r.notice.warning)
    }

    // MARK: P2 · coming back from the lock screen

    /// `testLoginWindowAndKey`: the key and `loginwindow` both seen, then each later reading. Was: the
    /// key gone with another app in front resumed blocking. Now only a notice or Block Again does.
    func testAfterTheKeyOnlyANoticeOrBlockAgainResumes() {
        for front: Bool? in [nil, true, false] {
            for key in [true, false] {
                let r = Rig()
                r.engage()
                r.lock.systemWillSleep()
                r.system.desktop = DesktopReading(onConsole: true, screenLockKey: true, loginWindowFront: true)
                r.lock.screen(locked: true)
                tick(r)
                r.system.desktop = DesktopReading(onConsole: true, screenLockKey: key, loginWindowFront: front)
                tick(r, 30)
                XCTAssertEqual(r.input.mode, .passAll, "front \(String(describing: front)) key \(key)")
                if !key && front != true {
                    r.lock.lock()   // Block Again
                    XCTAssertEqual(r.input.mode, .blockAll)
                }
            }
        }
    }

    /// `testKeyWithUnreadableConsole`: the key while the session can't be read. Was: forgotten, and
    /// blocking resumed.
    func testTheKeyWithAnUnreadableSessionHoldsThePause() {
        let r = Rig()
        r.engage()
        r.system.desktop = DesktopReading(onConsole: nil, screenLockKey: true, loginWindowFront: nil)
        tick(r)
        XCTAssertTrue(r.lock.tracker.inSpell)
        r.system.desktop = DesktopReading(onConsole: true, loginWindowFront: nil)
        tick(r, 30)
        XCTAssertEqual(r.input.mode, .passAll)
    }

    /// `testNewLockedNoticeWhileLoginWindowLeaves`: a fresh "locked" notice while another app comes to
    /// the front. Was: blocking on the lock screen for 30 ticks.
    func testAFreshLockedNoticeHoldsThePause() {
        let r = Rig()
        r.engage()
        r.system.desktop = DesktopReading(onConsole: true, screenLockKey: true, loginWindowFront: true)
        tick(r)
        r.system.desktop = DesktopReading(onConsole: true, loginWindowFront: false)
        r.lock.screen(locked: true)
        tick(r, 30)
        XCTAssertEqual(r.input.mode, .passAll)
        XCTAssertTrue(r.released.isEmpty)
    }
}

/// QA round 4's updater cases.
@MainActor
final class QARoundFourUpdaterTests: XCTestCase {
    private let suite = "com.laldinsoft.latch.tests.r4." + UUID().uuidString
    private var backend: FakeBackend!
    private var prompts: FakePrompts!
    private var latch: FakeLock!

    override func setUp() async throws {
        backend = FakeBackend()
        prompts = FakePrompts()
        latch = FakeLock()
        prompts.lockCount = { [unowned self] in latch.locks }
    }

    override func tearDown() async throws { UserDefaults(suiteName: suite)!.removePersistentDomain(forName: suite) }

    private func makeUpdater() -> Updater {
        Updater(backend: backend, prompts: prompts, current: AppVersion("0.3.0"), defaults: UserDefaults(suiteName: suite)!,
                autoCheck: { true }, autoInstall: { false },
                canAct: { [unowned self] in latch.canAct }, isQuiet: { [unowned self] in latch.isQuiet },
                lockCount: { [unowned self] in latch.locks })
    }

    private func until(_ condition: () -> Bool) async {
        for _ in 0..<1000 where !condition() { await Task.yield() }
        XCTAssertTrue(condition(), "timed out")
    }

    /// `testOfferClickBeforeLockThenDownload`: Install clicked in the window, then a lock asked for
    /// before the answer is acted on; the lock expires and the download ends 4 s later. Was: swapped and
    /// relaunched then. Now the count is the click's, so the install waits for the unlocked minute.
    func testALockAskedForRightAfterTheWindowsClickHoldsTheInstall() async {
        prompts.holdOffer = true
        backend.holdPrepare = true
        let u = makeUpdater()
        let task = Task { await u.check(userInitiated: true) }
        await until { prompts.offerHold != nil }
        prompts.clickInstall()
        latch.ask()   // same turn: after the button, before the answer task resumes
        await until { backend.prepareHold != nil }
        latch.wait(4)
        backend.holdPrepare = false
        backend.resumePrepare()
        await task.value
        XCTAssertEqual(backend.commits, 0, "held")
        XCTAssertTrue(u.approved)
        latch.wait(57)
        await u.tick()
        XCTAssertEqual(backend.commits, 1, "a minute after the request")
    }

    /// Release Notes opens the page only if Latch may still show a window when the answer is acted on.
    func testReleaseNotesChecksTheGateAgain() async {
        for lockAsked in [false, true] {
            prompts = FakePrompts()
            prompts.holdOffer = true
            latch = FakeLock()
            var opened: [URL] = []
            let u = makeUpdater()
            u.openPage = { opened.append($0) }
            let task = Task { await u.check(userInitiated: true) }
            await until { prompts.offerHold != nil }
            prompts.answer(.releaseNotes)
            if lockAsked { latch.ask() }
            await task.value
            XCTAssertEqual(opened, lockAsked ? [] : [backend.release.page], "lock asked: \(lockAsked)")
            XCTAssertTrue(u.isDeclined(AppVersion("0.4.0")!), "Release Notes counts as Not Now")
            XCTAssertEqual(backend.prepares, 0)
        }
    }
}
