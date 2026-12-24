import Foundation
import LatchCore
import XCTest
@testable import Latch

// Stand-ins. Nothing in these tests installs an event tap, posts an event, shows a prompt, holds a
// power assertion, locks the screen or opens a window.

@MainActor
final class FakeInput: InputBlocking {
    var startSucceeds = true
    var working = true
    var reviveSucceeds = true
    /// What the next coverage checks find.
    var coverage = Coverage.full
    /// Hold coverage answers until `answerCoverage()`.
    var holdCoverage = false
    private var pendingCoverage: [@MainActor (Coverage) -> Void] = []
    private(set) var starts = 0, stops = 0, revives = 0, coverageChecks = 0
    private(set) var applied: [(mode: TapMode, routing: PromptRouting, generation: Int, clickUnlocks: Bool)] = []
    var onSignal: ((InputDecision.Signal, Int) -> Void)?
    var onStallEnded: ((TimeInterval) -> Void)?
    var installed = false

    func start() -> Bool { starts += 1; installed = startSucceeds; return startSucceeds }
    func stop() { stops += 1; installed = false }
    var isWorking: Bool { installed && working }
    func revive() -> Bool { revives += 1; if reviveSucceeds { working = true }; return reviveSucceeds }
    func apply(_ mode: TapMode, _ routing: PromptRouting, generation: Int, clickUnlocks: Bool) {
        applied.append((mode, routing, generation, clickUnlocks))
    }
    func checkCoverage(_ done: @escaping @MainActor (Coverage) -> Void) {
        coverageChecks += 1
        if holdCoverage { pendingCoverage.append(done) } else { done(coverage) }
    }
    func answerCoverage() { let p = pendingCoverage; pendingCoverage = []; p.forEach { $0(coverage) } }

    var mode: TapMode? { applied.last?.mode }
    var routing: PromptRouting? { applied.last?.routing }
    var generation: Int { applied.last?.generation ?? 0 }
    var clickUnlocks: Bool { applied.last?.clickUnlocks ?? false }
    /// A signal captured now (or in an earlier generation) reaching the main thread.
    func press(_ signal: InputDecision.Signal, capturedIn generation: Int? = nil) { onSignal?(signal, generation ?? self.generation) }
    /// Would the tap, as configured now, let this event through?
    func passes(_ e: InputEvent) -> Bool {
        guard let last = applied.last else { return true }
        return InputFilter.decide(e, mode: last.mode, routing: last.routing, clickUnlocks: last.clickUnlocks).pass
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
    var isHolding: Bool { held && holdSucceeds }
    func hold() -> Bool { held = true; holds += 1; return holdSucceeds }
    func release() { if held { releases += 1 }; held = false }
    func nudge() { nudges += 1 }
}

@MainActor
final class FakeNotice: LockNoticing {
    private(set) var shown: [String] = []
    private(set) var warning: String?
    private(set) var warnings: [String] = []
    private(set) var hides = 0
    func show(_ text: String) { shown.append(text) }
    func showWarning(_ text: String) { warning = text; warnings.append(text) }
    func clearWarning() { warning = nil }
    func hide() { hides += 1 }
}

@MainActor
final class FakeSystem: SystemStateReading {
    var hasAccessibility = true
    var secure = SecureInputState.off
    var reading = SessionReading(onConsole: true, loginDone: true, screenLockKey: false)
    func secureInput() -> SecureInputState { secure }
    func session() -> SessionReading { reading }
}

@MainActor
final class FakeLockScreen: LockScreenLocking {
    var available = true
    /// What asking does to the session (for example, the lock key appears).
    var effect: (() -> Void)?
    private(set) var asks = 0
    func lockScreen() -> Bool { asks += 1; if available { effect?() }; return available }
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
    let notice = FakeNotice(), system = FakeSystem(), lockScreen = FakeLockScreen(), timers = FakeTimers()
    var wall = Date(timeIntervalSince1970: 1_800_000_000)
    var monotonic: TimeInterval = 1_000
    var uptime: UInt64 = 1_000_000_000
    var busy = false
    private(set) var idleQueue: [@MainActor () -> Void] = []
    private(set) var refused: [[LockBlocker]] = []
    private(set) var released: [UnlockReason] = []

    lazy var lock: LockController = {
        var env = Environment()
        env.now = { [unowned self] in wall }
        env.monotonic = { [unowned self] in monotonic }
        env.uptime = { [unowned self] in uptime }
        env.isBusy = { [unowned self] in busy }
        env.whenIdle = { [unowned self] block in idleQueue.append(block) }
        let c = LockController(input: input, auth: auth, locator: locator, awake: awake, notice: notice, system: system,
                               lockScreen: lockScreen, scheduler: timers.scheduler, environment: env)
        c.onRefused = { [unowned self] in refused.append($0) }
        c.onReleased = { [unowned self] in released.append($0) }
        return c
    }()

    func runIdle() { let q = idleQueue; idleQueue = []; q.forEach { $0() } }
    func advance(_ seconds: TimeInterval) { wall += seconds; monotonic += seconds; uptime += UInt64(seconds * 1e9) }

    /// Locks and lets the coverage check succeed.
    func engage(prompt: Bool = false) {
        lock.lock()
        if prompt { input.press(.escape) }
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
        r.system.reading = SessionReading()
        r.lock.lock()
        guard case .desktopNotConfirmed? = r.refused.first?.first, r.refused.first?.count == 1 else {
            return XCTFail("\(r.refused)")
        }
        XCTAssertEqual(r.input.starts, 0)
    }

    func testATapThatWontStartUnlocksAtOnce() {
        r.input.startSucceeds = false
        r.lock.lock()
        XCTAssertEqual(r.released, [.tapLost])
        XCTAssertEqual(r.lock.phase, .unlocked)
        XCTAssertEqual(r.awake.holds, 0)
    }

    // MARK: Saying "Locked" only when it is (QA L4)

    func testLockedIsSaidOnlyAfterCoverageIsSeen() {
        r.input.holdCoverage = true
        r.lock.lock()
        XCTAssertEqual(r.lock.phase, .locked)
        XCTAssertEqual(r.lock.protection, .checking)
        XCTAssertEqual(r.input.mode, .blockAll, "already blocking while it checks")
        XCTAssertTrue(r.notice.shown.isEmpty, "but not saying so")
        r.input.answerCoverage()
        XCTAssertEqual(r.lock.protection, .on)
        XCTAssertEqual(r.notice.shown, [Strings.lockedNotice])
    }

    func testPartialCoverageEndsTheLockAtOnce() {
        for cov in [Coverage(keyboard: false, mouse: true), Coverage(keyboard: true, mouse: false), Coverage(keyboard: false, mouse: false)] {
            r = Rig()
            r.input.coverage = cov
            r.lock.lock()
            assertFullyReleased(.notCovered)
            XCTAssertEqual(r.lock.lastCoverage, cov)
            XCTAssertTrue(r.notice.shown.isEmpty, "never said Locked")
        }
    }

    /// Review round 2: a failed check while locked must never end the lock (a slow check would be a
    /// way to unlock). It says so, lets a click open the prompt, and checks again.
    func testLosingCoverageLaterKeepsTheLockAndSaysSo() {
        for cov in [Coverage(keyboard: false, mouse: true), Coverage(keyboard: true, mouse: false)] {
            r = Rig()
            r.engage()
            r.input.coverage = cov
            r.timers.fire(LockTiming.coverageInterval)
            XCTAssertEqual(r.lock.phase, .locked)
            XCTAssertTrue(r.released.isEmpty)
            XCTAssertEqual(r.lock.protection, .unverified)
            XCTAssertEqual(r.notice.warning, Strings.unverifiedNotice)
            XCTAssertTrue(r.input.clickUnlocks)
            XCTAssertEqual(r.input.mode, .blockAll)
            r.input.coverage = .full
            r.timers.fire(LockTiming.coverageInterval)
            XCTAssertEqual(r.lock.protection, .on)
            XCTAssertNil(r.notice.warning)
            XCTAssertFalse(r.input.clickUnlocks)
        }
    }

    func testARevivedTapIsCheckedAgainAndStaysLocked() {
        r.engage()
        r.input.working = false
        r.input.coverage = Coverage(keyboard: false, mouse: true)
        r.timers.fire(LockTiming.watchdogInterval)
        XCTAssertEqual(r.input.revives, 1)
        XCTAssertEqual(r.lock.phase, .locked)
        XCTAssertEqual(r.lock.protection, .unverified)
    }

    func testNoCoverageCheckDuringAPromptOrJustAfter() {
        r.engage(prompt: true)
        let checks = r.input.coverageChecks
        r.timers.fire(LockTiming.coverageInterval)
        XCTAssertEqual(r.input.coverageChecks, checks, "not while the prompt is up")
        r.auth.answer(.cancelled)
        r.timers.fire(LockTiming.coverageInterval)
        XCTAssertEqual(r.input.coverageChecks, checks, "not just after it: its secure input can linger")
        r.advance(LockController.quietAfterPrompt)
        r.timers.fire(LockTiming.coverageInterval)
        XCTAssertEqual(r.input.coverageChecks, checks + 1)
    }

    func testAQueuedLockIsCoalescedAndDroppedWhenStale() {
        r.busy = true
        r.lock.lock()
        r.lock.lock()
        XCTAssertEqual(r.idleQueue.count, 1, "one waiting request at most")
        r.advance(LockController.deferredLockLimit + 1)
        r.busy = false
        r.runIdle()
        XCTAssertEqual(r.input.starts, 0, "the alert stayed up too long: dropped")
        r.busy = true
        r.lock.lock()
        r.busy = false
        r.runIdle()
        XCTAssertEqual(r.lock.protection, .on, "a prompt close is done")
    }

    func testAFailedHandOverWhilePausedSaysPaused() {
        r.engage()
        for _ in 1...3 { r.input.press(.escape); r.auth.answer(.unavailable(-1)) }
        XCTAssertEqual(r.lock.protection, .handingOver)
        r.system.reading.onConsole = false
        r.lock.watchdogTick()
        XCTAssertEqual(r.lock.protection, .paused(.away), "not blocking, so not 'handing over'")
        r.timers.fire(LockTiming.handOverTimeout)
        XCTAssertEqual(r.lock.protection, .paused(.away), "and never 'Locked' while passing everything")
        XCTAssertEqual(r.input.mode, .passAll)
    }

    func testARevivedTapThatCoversStaysLocked() {
        r.engage()
        let checks = r.input.coverageChecks
        r.input.working = false
        r.timers.fire(LockTiming.watchdogInterval)
        XCTAssertEqual(r.input.coverageChecks, checks + 1)
        XCTAssertEqual(r.lock.protection, .on)
    }

    func testADisabledTapThatWontReviveEndsTheLock() {
        r.engage()
        r.input.working = false
        r.input.reviveSucceeds = false
        r.timers.fire(LockTiming.watchdogInterval)
        assertFullyReleased(.tapLost)
    }

    // MARK: The lock

    func testLockingBlocksKeepsAwakeAndWatches() {
        r.engage()
        XCTAssertEqual(r.lock.phase, .locked)
        XCTAssertEqual(r.input.mode, .blockAll)
        XCTAssertTrue(r.awake.held)
        XCTAssertEqual(r.timers.live(LockTiming.watchdogInterval).count, 1)
        XCTAssertEqual(r.timers.live(LockTiming.userActivityInterval).count, 1)
        XCTAssertEqual(r.timers.live(LockTiming.coverageInterval).count, 1)
        r.timers.fire(LockTiming.userActivityInterval)
        XCTAssertEqual(r.awake.nudges, 1)
    }

    func testTouchesShowTheMessageOnlyWhileLocked() {
        r.input.press(.touched)
        XCTAssertTrue(r.notice.shown.isEmpty, "unlocked")
        r.engage()
        r.input.press(.touched)
        XCTAssertEqual(r.notice.shown, [Strings.lockedNotice, Strings.lockedNotice])
        r.input.press(.escape)
        r.input.press(.touched)
        XCTAssertEqual(r.notice.shown.count, 2, "not while the prompt is up")
    }

    // MARK: Alerts and menus (QA L5)

    func testALockAskedForInsideAnAlertOrMenuWaitsAndChecksAgain() {
        r.busy = true
        r.lock.lock()
        XCTAssertEqual(r.input.starts, 0, "not inside the alert")
        XCTAssertEqual(r.idleQueue.count, 1)
        r.busy = false
        r.system.hasAccessibility = false   // something changed meanwhile
        r.runIdle()
        XCTAssertEqual(r.refused, [[.noAccessibility]], "the checks ran again")
        XCTAssertEqual(r.input.starts, 0)
        r.system.hasAccessibility = true
        r.lock.lock()
        XCTAssertEqual(r.lock.protection, .on)
    }

    // MARK: The prompt

    func testEscapeShowsThePromptWithNothingRoutedYet() {
        r.engage(prompt: true)
        XCTAssertEqual(r.auth.begins, 1)
        XCTAssertEqual(r.input.mode, .prompt)
        XCTAssertEqual(r.input.routing, PromptRouting.none, "nothing passes until the prompt's window is found")
        XCTAssertEqual(r.timers.live(LockTiming.promptTimeout).count, 1)
        XCTAssertEqual(r.timers.live(LockTiming.routingInterval).count, 1)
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
            XCTAssertTrue(r.input.installed)
            XCTAssertTrue(r.awake.held)
            XCTAssertEqual(r.notice.shown.last, text)
            XCTAssertTrue(r.released.isEmpty)
            XCTAssertEqual(r.timers.live(LockTiming.promptTimeout).count, 0, "the prompt's timers stop with it")
            XCTAssertEqual(r.timers.live(LockTiming.watchdogInterval).count, 1, "the lock's don't")
            r.input.press(.escape)
            XCTAssertEqual(r.auth.begins, 2, "Esc offers a new prompt")
        }
    }

    func testAPromptLeftAloneTimesOutAndALateSuccessIsIgnored() {
        r.engage(prompt: true)
        r.timers.fire(LockTiming.promptTimeout)
        XCTAssertEqual(r.lock.phase, .locked)
        XCTAssertEqual(r.auth.cancels, 1, "the prompt is taken down")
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
        XCTAssertEqual(r.lock.phase, .authenticating(attempt: 2))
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
        r.locator.current = PromptRouting(keyboardToPrompt: true, window: rect)
        r.timers.fire(LockTiming.routingInterval)
        XCTAssertEqual(r.input.routing?.window, rect)
        XCTAssertEqual(r.input.routing?.validUntil, r.uptime + PromptRouting.lifetime, "valid for two lookups only")
        XCTAssertEqual(r.locator.moves, [rect], "pointer put on the prompt")
        r.timers.fire(LockTiming.routingInterval)
        XCTAssertEqual(r.locator.moves.count, 1, "not dragged back while it stays put")
        r.auth.answer(.failed)
        XCTAssertEqual(r.input.routing, PromptRouting.none, "nothing reaches the old prompt's place once it's gone")
    }

    // MARK: Interruptions

    func testSleepTakesThePromptDownAndStaysLocked() {
        r.engage(prompt: true)
        r.lock.systemWillSleep()
        XCTAssertEqual(r.lock.phase, .locked)
        XCTAssertEqual(r.auth.cancels, 1)
        XCTAssertTrue(r.input.installed)
    }

    /// While another user has the screen, or the macOS lock screen is up, the tap passes everything and
    /// Latch says so; it blocks again, after checking, when the desktop is back.
    func testAnotherUserOrTheLockScreenPauseTheLock() {
        r.engage(prompt: true)
        r.lock.session(active: false)
        XCTAssertEqual(r.lock.phase, .locked)
        XCTAssertEqual(r.auth.cancels, 1)
        XCTAssertEqual(r.input.mode, .passAll)
        XCTAssertEqual(r.lock.protection, .paused(.away))
        XCTAssertFalse(r.awake.held, "no keep-awake while not blocking")
        r.advance(6)
        r.system.reading.onConsole = true
        r.lock.session(active: true)
        XCTAssertEqual(r.input.mode, .blockAll)
        XCTAssertEqual(r.lock.protection, .on)
        XCTAssertTrue(r.awake.held)

        r.system.reading.screenLockKey = true
        r.lock.screen(locked: true)
        XCTAssertEqual(r.input.mode, .passAll)
        XCTAssertEqual(r.lock.protection, .paused(.screenLocked))
        r.input.press(.touched)
        XCTAssertEqual(r.notice.shown.filter { $0 == Strings.lockedNotice }.count, 1, "no message over the lock screen")
        r.system.reading.screenLockKey = false
        r.lock.screen(locked: false)
        XCTAssertEqual(r.input.mode, .blockAll)
        XCTAssertEqual(r.lock.phase, .locked, "still locked after the Mac's own unlock")
    }

    func testTheWatchdogNoticesTheLockScreenToo() {
        r.engage()
        r.system.reading.screenLockKey = true
        r.timers.fire(LockTiming.watchdogInterval)
        XCTAssertEqual(r.input.mode, .passAll)
        r.system.reading.screenLockKey = false
        r.timers.fire(LockTiming.watchdogInterval)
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

    func testAStallIsReportedWhenServiceResumes() {
        r.engage()
        r.input.onStallEnded?(12.4)
        XCTAssertEqual(r.notice.shown.last, Strings.stalledNotice(seconds: 12))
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

    func testUpdateAlertsAreNeverShownWhileLocked() {
        var phase = LockPhase.locked
        let prompts = AlertPrompts(suppressed: { phase != .unlocked })
        XCTAssertFalse(prompts.offer(FakeBackend().release, current: AppVersion("0.1.0")), "an offer while locked is Not Now")
        prompts.inform("title", "text")  // would hang the test in runModal if it were shown
        phase = .authenticating(attempt: 1)
        XCTAssertFalse(prompts.offer(FakeBackend().release, current: AppVersion("0.1.0")))
    }
}
