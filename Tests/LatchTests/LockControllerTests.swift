import Foundation
import LatchCore
import XCTest
@testable import Latch

// Stand-ins. Nothing in these tests installs an event tap, posts an event, shows a prompt, holds a
// power assertion or opens a window.

@MainActor
final class FakeInput: InputBlocking {
    var startSucceeds = true
    var working = true
    var reviveSucceeds = true
    /// What the system's tap list would report; nil: our tap isn't in it.
    var report: TapReport? = TapReport(enabled: true, coverage: .full)
    private(set) var starts = 0, stops = 0, revives = 0, inspections = 0
    private(set) var applied: [(mode: TapMode, routing: PromptRouting, generation: Int, clickUnlocks: Bool)] = []
    var onSignal: ((InputDecision.Signal, Int) -> Void)?
    var onStallEnded: ((TimeInterval) -> Void)?
    var installed = false

    func start() -> Bool { starts += 1; installed = startSucceeds; return startSucceeds }
    func stop() { stops += 1; installed = false }
    var isWorking: Bool { installed && working }
    func revive() -> Bool { revives += 1; if reviveSucceeds { working = true }; return reviveSucceeds }
    /// The tap switching itself back on from its callback (`TapContext`), between ticks.
    var revivals = 0
    /// Reports for the next reads, in order, before `report` applies again (a read that fails once).
    var nextReports: [TapReport?] = []
    func apply(_ mode: TapMode, _ routing: PromptRouting, generation: Int, clickUnlocks: Bool) {
        applied.append((mode, routing, generation, clickUnlocks))
    }
    func inspect() -> TapReport? {
        inspections += 1
        guard installed else { return nil }
        return nextReports.isEmpty ? report : nextReports.removeFirst()
    }

    var mode: TapMode? { applied.last?.mode }
    var routing: PromptRouting? { applied.last?.routing }
    var generation: Int { applied.last?.generation ?? 0 }
    var clickUnlocks: Bool { applied.last?.clickUnlocks ?? false }
    /// A signal captured now (or in an earlier generation) reaching the main thread.
    func press(_ signal: InputDecision.Signal, capturedIn generation: Int? = nil) { onSignal?(signal, generation ?? self.generation) }
    /// Would the tap, as configured now, let this event through? (`onPrompt`: the window under the
    /// pointer is the prompt's at that moment.)
    func passes(_ e: InputEvent, onPrompt: Bool = true) -> Bool {
        guard let last = applied.last else { return true }
        return InputFilter.decide(e, mode: last.mode, routing: last.routing, clickUnlocks: last.clickUnlocks,
                                  promptUnderPointer: { _ in onPrompt }).pass
    }
}

@MainActor
final class FakeAuth: Authenticating {
    var problemText: String?
    private(set) var begins = 0, cancels = 0
    private var completions: [@MainActor (AuthOutcome) -> Void] = []
    func problem() -> String? { problemText }
    func begin(_ completion: @escaping @MainActor (AuthOutcome) -> Void) { begins += 1; completions.append(completion) }
    func cancel() { cancels += 1 }
    /// LocalAuthentication answers prompt `n` (1-based; default the latest).
    func answer(_ outcome: AuthOutcome, prompt n: Int? = nil) { completions[(n ?? completions.count) - 1](outcome) }
}

@MainActor
final class FakeLocator: PromptLocating {
    var current = PromptRouting.none
    var pointer: CGPoint? = CGPoint(x: 5, y: 5)
    private(set) var moves: [CGRect] = []
    private(set) var starts = 0
    func promptStarted() { starts += 1 }
    func routing(validUntil: UInt64) -> PromptRouting {
        var r = current
        r.validUntil = validUntil
        return r
    }
    func pointerLocation() -> CGPoint? { pointer }
    func movePointer(into rect: CGRect) { moves.append(rect); pointer = CGPoint(x: rect.midX, y: rect.midY) }
}

@MainActor
final class FakeAwake: AwakeHolding {
    var holdSucceeds = true
    private(set) var held = false
    private(set) var holds = 0, releases = 0, nudges = 0
    func hold() -> Bool { if !held { holds += 1 }; held = true; return holdSucceeds }
    func release() { if held { releases += 1 }; held = false }
    func nudge() { nudges += 1 }
}

@MainActor
final class FakeNotice: LockNoticing {
    private(set) var shown: [String] = []
    private(set) var warning: String?
    private(set) var hides = 0
    /// As `LockedNotice`: `hide()` takes the panel down, a warning included, without clearing it.
    private(set) var warningOnScreen = false
    func show(_ text: String) { shown.append(text) }
    func showWarning(_ text: String) { warning = text; warningOnScreen = true }
    func clearWarning() { warning = nil; warningOnScreen = false }
    func hide() { hides += 1; warningOnScreen = false }
}

@MainActor
final class FakeSystem: SystemStateReading {
    var hasAccessibility = true
    var secure = SecureInputState.off
    var desktop = DesktopReading(onConsole: true, screenLockKey: false, loginWindowFront: false)
    func secureInput() -> SecureInputState { secure }
    func reading() -> DesktopReading { desktop }
}

/// Timers that only fire when the test says so.
@MainActor
final class FakeTimers {
    final class Entry {
        let interval: TimeInterval, repeats: Bool, body: @MainActor () -> Void
        var cancelled = false
        init(_ interval: TimeInterval, _ repeats: Bool, _ body: @escaping @MainActor () -> Void) {
            self.interval = interval; self.repeats = repeats; self.body = body
        }
    }
    private(set) var entries: [Entry] = []

    var scheduler: Scheduler {
        Scheduler(
            repeating: { [unowned self] i, body in let e = Entry(i, true, body); entries.append(e); return { e.cancelled = true } },
            once: { [unowned self] i, body in let e = Entry(i, false, body); entries.append(e); return { e.cancelled = true } })
    }

    func live(_ interval: TimeInterval) -> [Entry] { entries.filter { !$0.cancelled && $0.interval == interval } }
    func fire(_ interval: TimeInterval) { for e in live(interval) { if !e.repeats { e.cancelled = true }; e.body() } }
}

/// A controller with stand-ins and test clocks.
@MainActor
final class Rig {
    let input = FakeInput(), auth = FakeAuth(), locator = FakeLocator(), awake = FakeAwake()
    let notice = FakeNotice(), system = FakeSystem(), timers = FakeTimers()
    var monotonic: TimeInterval = 1_000
    var uptime: UInt64 = 1_000_000_000
    var busy = false
    private(set) var idleQueue: [@MainActor () -> Void] = []
    private(set) var refused: [[LockBlocker]] = []
    private(set) var released: [UnlockReason] = []

    lazy var lock: LockController = {
        var env = Environment()
        env.monotonic = { [unowned self] in monotonic }
        env.uptime = { [unowned self] in uptime }
        env.isBusy = { [unowned self] in busy }
        env.whenIdle = { [unowned self] block in idleQueue.append(block) }
        let c = LockController(input: input, auth: auth, locator: locator, awake: awake, notice: notice, system: system,
                               scheduler: timers.scheduler, environment: env)
        c.onRefused = { [unowned self] in refused.append($0) }
        c.onReleased = { [unowned self] in released.append($0) }
        return c
    }()

    func runIdle() { let q = idleQueue; idleQueue = []; q.forEach { $0() } }
    func advance(_ seconds: TimeInterval) { monotonic += seconds; uptime += UInt64(seconds * 1e9) }

    func engage(prompt: Bool = false) {
        lock.lock()
        if prompt { input.press(.escape) }
    }

    /// The tap read back again, until the tries run out (`LockTiming.verifyAttempts`).
    func retryReads() {
        for _ in 1..<LockTiming.verifyAttempts { timers.fire(LockTiming.verifyRetryInterval) }
    }
}

@MainActor
final class LockControllerTests: XCTestCase {
    private var r: Rig!

    override func setUp() async throws { r = Rig() }

    /// The state after any lock ends: no tap, nothing held, no timers left.
    private func assertFullyReleased(_ reason: UnlockReason, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(r.lock.phase, .unlocked, file: file, line: line)
        XCTAssertEqual(r.released.last, reason, file: file, line: line)
        XCTAssertFalse(r.input.installed, "tap removed", file: file, line: line)
        XCTAssertEqual(r.input.mode, .passAll, file: file, line: line)
        XCTAssertFalse(r.awake.held, "Mac may sleep again", file: file, line: line)
        XCTAssertEqual(r.lock.protection, .off, file: file, line: line)
        XCTAssertTrue(r.timers.entries.allSatisfy(\.cancelled), "no timer left running", file: file, line: line)
    }

    // MARK: Refusals

    func testNoAccessibilityMeansNoLock() {
        r.system.hasAccessibility = false
        r.lock.lock()
        XCTAssertEqual(r.refused, [[.noAccessibility]])
        XCTAssertEqual(r.input.starts, 0)
        XCTAssertFalse(r.awake.held)
    }

    func testNoWayToAuthenticateMeansNoLock() {
        r.auth.problemText = "No password is set"
        r.lock.lock()
        XCTAssertEqual(r.refused, [[.cannotAuthenticate("No password is set")]])
        XCTAssertEqual(r.input.starts, 0)
    }

    func testSecureInputMeansNoLock() {
        r.system.secure = .on(owner: "Terminal", isPrompt: false)
        r.lock.lock()
        XCTAssertEqual(r.refused, [[.secureInput(owner: "Terminal")]])
        XCTAssertEqual(r.input.starts, 0)
    }

    func testAnUnreadableSessionMeansNoLock() {
        r.system.desktop = DesktopReading(onConsole: nil)
        r.lock.lock()
        guard case .desktopNotConfirmed? = r.refused.first?.first, r.refused.first?.count == 1 else {
            return XCTFail("\(r.refused)")
        }
        XCTAssertEqual(r.input.starts, 0)
    }

    func testATapThatWontStartUnlocksAtOnce() {
        r.input.startSucceeds = false
        r.lock.lock()
        // Nothing was ever locked: the "Latch didn't lock" alert, not "Latch stopped locking" (writer's note).
        XCTAssertEqual(r.released, [.notCovered])
        XCTAssertEqual(r.lock.lastCoverage, Coverage(keyboard: false, mouse: false))
        XCTAssertEqual(r.awake.holds, 0)
        XCTAssertTrue(r.notice.shown.isEmpty)
    }

    /// The writer's note: the menu's locked line says "Locked" only for a confirmed block.
    func testOnlyAConfirmedBlockIsLockedInTheMenu() {
        for p: Protection in [.off, .verifying, .paused(.screenLocked), .paused(.away), .paused(.unknown("x")), .typingLeaks(owner: nil)] {
            XCTAssertNotEqual(MenuBarController.statusLine(p), Strings.lockedLine, "\(p)")
        }
        XCTAssertEqual(MenuBarController.statusLine(.on), Strings.lockedLine)
    }

    // MARK: The tap, read back (QA L4, round 2)

    /// Round 3: read again a few times, under a second, before giving up; never "Locked" meanwhile.
    func testATapNotReportedWholeAtLockTimeEndsTheLockAfterItsTries() {
        for report: TapReport? in [nil, TapReport(enabled: false, coverage: .full),
                                   TapReport(enabled: true, coverage: Coverage(keyboard: false, mouse: true)),
                                   TapReport(enabled: true, coverage: Coverage(keyboard: true, mouse: false))] {
            r = Rig()
            r.input.report = report
            r.lock.lock()
            XCTAssertEqual(r.lock.protection, .verifying)
            XCTAssertEqual(MenuBarController.statusLine(r.lock.protection), Strings.verifyingLine)
            XCTAssertTrue(r.released.isEmpty, "not on the first read")
            r.retryReads()
            assertFullyReleased(.notCovered)
            XCTAssertEqual(r.input.inspections, LockTiming.verifyAttempts)
            XCTAssertTrue(r.notice.shown.isEmpty, "never said Locked")
            XCTAssertEqual(r.awake.holds, 0)
        }
    }

    func testAReadThatFailsOnceAtLockTimeStillLocks() {
        r.input.nextReports = [nil, TapReport(enabled: true, coverage: Coverage(keyboard: false, mouse: true))]
        r.lock.lock()
        XCTAssertTrue(r.notice.shown.isEmpty)
        r.timers.fire(LockTiming.verifyRetryInterval)
        XCTAssertEqual(r.lock.protection, .verifying)
        r.timers.fire(LockTiming.verifyRetryInterval)
        XCTAssertEqual(r.lock.protection, .on)
        XCTAssertEqual(r.notice.shown, [Strings.lockedNotice], "said once it is true")
        XCTAssertTrue(r.released.isEmpty)
    }

    func testARevivedTapIsReadBack() {
        r.engage()
        r.input.working = false
        r.timers.fire(LockTiming.watchdogInterval)
        XCTAssertEqual(r.input.revives, 1)
        XCTAssertEqual(r.lock.protection, .on)
        r.input.working = false
        r.input.report = TapReport(enabled: true, coverage: Coverage(keyboard: false, mouse: true))
        r.timers.fire(LockTiming.watchdogInterval)
        XCTAssertEqual(r.lock.protection, .verifying)
        r.retryReads()
        assertFullyReleased(.tapLost)
    }

    func testADisabledTapThatWontReviveEndsTheLock() {
        r.engage()
        r.input.working = false
        r.input.reviveSucceeds = false
        r.timers.fire(LockTiming.watchdogInterval)
        XCTAssertEqual(r.lock.protection, .verifying)
        r.retryReads()
        assertFullyReleased(.tapLost)
        XCTAssertEqual(r.input.revives, LockTiming.verifyAttempts)
    }

    // MARK: The lock

    func testLockingBlocksKeepsAwakeWatchesAndSaysSo() {
        r.engage()
        XCTAssertEqual(r.lock.phase, .locked)
        XCTAssertEqual(r.lock.protection, .on)
        XCTAssertEqual(r.input.mode, .blockAll)
        XCTAssertTrue(r.awake.held)
        XCTAssertEqual(r.notice.shown, [Strings.lockedNotice])
        XCTAssertEqual(r.timers.live(LockTiming.watchdogInterval).count, 1)
        XCTAssertEqual(r.timers.live(LockTiming.userActivityInterval).count, 1)
        r.timers.fire(LockTiming.userActivityInterval)
        XCTAssertEqual(r.awake.nudges, 1)
    }

    func testTouchesShowTheMessageOnlyWhileBlocking() {
        r.input.press(.touched)
        XCTAssertTrue(r.notice.shown.isEmpty, "unlocked")
        r.engage()
        r.input.press(.touched)
        XCTAssertEqual(r.notice.shown, [Strings.lockedNotice, Strings.lockedNotice])
        r.input.press(.escape)
        r.input.press(.touched)
        XCTAssertEqual(r.notice.shown.count, 2, "not while the prompt is up")
    }

    // MARK: Alerts and menus

    func testALockAskedForInsideAnAlertOrMenuWaitsAndChecksAgain() {
        r.busy = true
        r.lock.lock()
        XCTAssertEqual(r.input.starts, 0, "not inside the alert")
        r.busy = false
        r.system.hasAccessibility = false   // something changed meanwhile
        r.runIdle()
        XCTAssertEqual(r.refused, [[.noAccessibility]], "the checks ran again")
    }

    /// QA round 2, `testDeferredAgeRenewsAndSurvivesSession`: was, a requeue reset the clock and a
    /// session change didn't drop it. Now: one request, one expiry from the press.
    func testAWaitingLockKeepsItsTimeAndDiesWithAnyChange() {
        r.busy = true
        r.lock.lock(requestedAt: r.monotonic)
        r.advance(1.9)
        r.runIdle()                       // the default loop ran, but the alert is still up
        XCTAssertEqual(r.idleQueue.count, 1, "the same request waits again")
        r.advance(0.2)
        r.busy = false
        r.runIdle()
        XCTAssertEqual(r.input.starts, 0, "2.1 s after the press: dropped")

        for change in [{ self.r.lock.systemWillSleep() }, { self.r.lock.session(active: false); self.r.lock.session(active: true) }] {
            r = Rig()
            r.busy = true
            r.lock.lock()
            change()
            r.busy = false
            r.runIdle()
            XCTAssertEqual(r.input.starts, 0, "dropped on sleep or a session change")
        }
    }

    /// QA round 2, `testQueueCanRelockAfterSuccess`: was, an old request relocked after an unlock.
    func testAWaitingLockDiesWithALockAndUnlock() {
        r.busy = true
        r.lock.lock()
        r.busy = false
        r.engage(prompt: true)
        r.auth.answer(.success)
        r.runIdle()
        XCTAssertEqual(r.released, [.authenticated])
        XCTAssertEqual(r.input.starts, 1, "not locked again")
        XCTAssertEqual(r.lock.phase, .unlocked)
    }

    func testOnlyOneRequestWaits() {
        r.busy = true
        r.lock.lock()
        r.lock.lock()
        XCTAssertEqual(r.idleQueue.count, 1)
    }

    // MARK: The prompt

    func testEscapeShowsThePromptWithNothingRoutedYet() {
        r.engage(prompt: true)
        XCTAssertEqual(r.auth.begins, 1)
        XCTAssertEqual(r.input.mode, .prompt)
        XCTAssertEqual(r.input.routing, PromptRouting.none)
        XCTAssertEqual(r.locator.starts, 1, "windows already on screen are noted first")
        XCTAssertEqual(r.timers.live(LockTiming.promptTimeout).count, 1)
    }

    func testSuccessUnlocksAndLetsEverythingGo() {
        r.engage(prompt: true)
        r.auth.answer(.success)
        assertFullyReleased(.authenticated)
    }

    func testEveryOtherAnswerStaysLocked() {
        for (outcome, text) in [(AuthOutcome.cancelled, Strings.lockedNotice), (.failed, Strings.stillLockedNotice),
                                (.unavailable(LAErrorCode.notInteractive), Strings.promptUnavailableNotice)] {
            r = Rig()
            r.engage(prompt: true)
            r.auth.answer(outcome)
            XCTAssertEqual(r.lock.phase, .locked, "\(outcome)")
            XCTAssertEqual(r.input.mode, .blockAll, "\(outcome)")
            XCTAssertTrue(r.awake.held)
            XCTAssertEqual(r.notice.shown.last, text)
            XCTAssertTrue(r.released.isEmpty)
            r.input.press(.escape)
            XCTAssertEqual(r.auth.begins, 2, "Esc offers a new prompt")
        }
    }

    /// Round 3, item 8: no "Locked" message after a prompt unless blocking is confirmed right then.
    func testNoLockedMessageAfterAPromptUnlessBlockingIsConfirmed() {
        r.engage(prompt: true)
        r.input.working = false          // the tap went off while the prompt was up
        r.auth.answer(.cancelled)
        XCTAssertEqual(r.notice.shown, [Strings.lockedNotice], "only the first, at lock time")
        r = Rig()
        r.engage(prompt: true)
        r.system.desktop.screenLockKey = true
        r.auth.answer(.failed)
        XCTAssertFalse(r.notice.shown.contains(Strings.stillLockedNotice), "not over the lock screen")
    }

    func testAPromptLeftAloneTimesOutAndALateSuccessIsIgnored() {
        r.engage(prompt: true)
        r.timers.fire(LockTiming.promptTimeout)
        XCTAssertEqual(r.lock.phase, .locked)
        XCTAssertEqual(r.auth.cancels, 1)
        r.auth.answer(.success)
        XCTAssertEqual(r.lock.phase, .locked)
        XCTAssertTrue(r.released.isEmpty)
    }

    func testEscapeDuringThePromptCancelsIt() {
        r.engage(prompt: true)
        r.input.press(.escape)
        XCTAssertEqual(r.lock.phase, .locked)
        XCTAssertEqual(r.auth.cancels, 1)
        r.input.press(.escape)
        r.auth.answer(.success, prompt: 1)
        XCTAssertEqual(r.lock.phase, .authenticating(attempt: 2), "the first prompt's answer counts for nothing")
        r.auth.answer(.success, prompt: 2)
        assertFullyReleased(.authenticated)
    }

    func testTheMenuShowsTheSamePrompt() {
        r.engage()
        r.lock.unlockChosen()
        XCTAssertEqual(r.auth.begins, 1)
        r.lock.unlockChosen()
        XCTAssertEqual(r.auth.begins, 1, "one prompt at a time")
    }

    func testRoutingFollowsThePromptAndExpires() {
        r.engage(prompt: true)
        let rect = CGRect(x: 600, y: 300, width: 260, height: 317)
        r.locator.current = PromptRouting(window: rect, pid: 50)
        r.lock.routingTick()
        XCTAssertEqual(r.input.routing?.window, rect)
        XCTAssertEqual(r.input.routing?.validUntil, r.uptime + PromptRouting.lifetime)
        XCTAssertEqual(r.locator.moves, [rect], "pointer put on the prompt")
        r.lock.routingTick()
        XCTAssertEqual(r.locator.moves.count, 1, "not dragged back while it stays put")
        r.auth.answer(.failed)
        XCTAssertEqual(r.input.routing, PromptRouting.none)
    }

    // MARK: Interruptions

    func testSleepTakesThePromptDownAndStaysLocked() {
        r.engage(prompt: true)
        r.lock.systemWillSleep()
        XCTAssertEqual(r.lock.phase, .locked)
        XCTAssertEqual(r.auth.cancels, 1)
        XCTAssertTrue(r.input.installed)
    }

    func testAnotherUserOrTheLockScreenPauseTheLock() {
        r.engage(prompt: true)
        r.lock.session(active: false)
        XCTAssertEqual(r.auth.cancels, 1)
        XCTAssertEqual(r.input.mode, .passAll)
        XCTAssertEqual(r.lock.protection, .paused(.away))
        XCTAssertFalse(r.awake.held, "no keep-awake while not blocking")
        r.lock.session(active: true)
        XCTAssertEqual(r.input.mode, .blockAll)
        XCTAssertEqual(r.lock.protection, .on)
        XCTAssertTrue(r.awake.held)

        r.system.desktop.loginWindowFront = true
        r.lock.screen(locked: true)
        XCTAssertEqual(r.input.mode, .passAll)
        XCTAssertEqual(r.lock.protection, .paused(.screenLocked))
        r.system.desktop.loginWindowFront = false
        r.lock.watchdogTick()
        XCTAssertEqual(r.input.mode, .passAll, "a locked notice was seen: loginwindow leaving isn't enough")
        r.lock.screen(locked: false)
        XCTAssertEqual(r.input.mode, .blockAll, "the unlocked notice: the desktop is back")
        XCTAssertEqual(r.lock.phase, .locked)

        // `loginwindow` as the only sign: its leaving is enough.
        r.system.desktop.loginWindowFront = true
        r.lock.watchdogTick()
        XCTAssertEqual(r.input.mode, .passAll)
        r.system.desktop.loginWindowFront = false
        r.lock.watchdogTick()
        XCTAssertEqual(r.input.mode, .blockAll)
    }

    // MARK: Things breaking

    func testAccessWithdrawnWhileLockedLetsGo() {
        r.engage(prompt: true)
        r.system.hasAccessibility = false
        r.timers.fire(LockTiming.watchdogInterval)
        assertFullyReleased(.accessLost)
    }

    func testQuittingLetsGo() {
        r.engage(prompt: true)
        r.lock.quit()
        assertFullyReleased(.quitting)
    }

    func testTheDebugDeadlineLetsGoWhateverTheState() {
        r.engage(prompt: true)
        r.lock.debugDeadline()
        assertFullyReleased(.debugDeadline)
        r.lock.debugDeadline()
        XCTAssertEqual(r.released, [.debugDeadline], "once")
    }

    /// Round 3, item 9: the stall message says only what is known.
    func testAStallIsReportedWithoutClaimingMore() {
        r.engage()
        r.input.onStallEnded?(12.4)
        XCTAssertEqual(r.notice.shown.last, Strings.stalledNotice(seconds: 12))
        XCTAssertFalse(Strings.stalledNotice(seconds: 12).contains("locked again"))
    }

    func testNothingHappensWhileUnlocked() {
        for f in [{ self.r.lock.watchdogTick() }, { self.r.lock.systemWillSleep() }, { self.r.lock.quit() },
                  { self.r.lock.routingTick() }, { self.r.input.press(.escape) }] {
            f()
        }
        XCTAssertEqual(r.lock.phase, .unlocked)
        XCTAssertEqual(r.auth.begins, 0)
        XCTAssertTrue(r.released.isEmpty)
        XCTAssertEqual(r.input.starts, 0)
    }
}
