import Foundation
import LatchCore
import XCTest
@testable import Latch

// Stand-ins. Nothing in these tests installs an event tap, shows a prompt, holds a power
// assertion or opens a window.

@MainActor
final class FakeInput: InputBlocking {
    var startSucceeds = true
    var working = true
    var reviveSucceeds = true
    private(set) var starts = 0, stops = 0, revives = 0, beats = 0
    func heartbeat() { beats += 1 }
    private(set) var applied: [(TapMode, PromptRouting)] = []
    var onSignal: ((InputDecision.Signal) -> Void)?
    var installed = false

    func start() -> Bool { starts += 1; installed = startSucceeds; return startSucceeds }
    func stop() { stops += 1; installed = false }
    var isWorking: Bool { installed && working }
    func revive() -> Bool { revives += 1; if reviveSucceeds { working = true }; return reviveSucceeds }
    func apply(_ mode: TapMode, _ routing: PromptRouting) { applied.append((mode, routing)) }

    var mode: TapMode? { applied.last?.0 }
    var routing: PromptRouting? { applied.last?.1 }
    func press(_ signal: InputDecision.Signal) { onSignal?(signal) }
}

@MainActor
final class FakeAuth: Authenticating {
    var problemText: String?
    private(set) var begins = 0, cancels = 0
    private var completions: [@MainActor (AuthOutcome) -> Void] = []
    func problem() -> String? { problemText }
    func begin(_ completion: @escaping @MainActor (AuthOutcome) -> Void) { begins += 1; completions.append(completion) }
    func cancel() { cancels += 1 }
    /// LocalAuthentication answers prompt `n` (1-based).
    func answer(_ outcome: AuthOutcome, prompt n: Int? = nil) { completions[(n ?? completions.count) - 1](outcome) }
}

@MainActor
final class FakeLocator: PromptLocating {
    var current = PromptRouting.none
    private(set) var moves: [CGRect] = []
    private(set) var starts = 0
    func promptStarted() { starts += 1 }
    func routing() -> PromptRouting { current }
    func movePointer(into rect: CGRect) { moves.append(rect) }
}

@MainActor
final class FakeAwake: AwakeHolding {
    private(set) var held = false
    private(set) var holds = 0, releases = 0, nudges = 0
    func hold() { held = true; holds += 1 }
    func release() { held = false; releases += 1 }
    func nudge() { nudges += 1 }
}

@MainActor
final class FakeNotice: LockNoticing {
    private(set) var shown: [String] = []
    private(set) var hides = 0
    func show(_ text: String) { shown.append(text) }
    func hide() { hides += 1 }
}

@MainActor
final class FakeSystem: SystemStateReading {
    var hasAccessibility = true
    var secure = SecureInputState.off
    var screenIsLocked: Bool? = false
    var sessionOnConsole = true
    func secureInput() -> SecureInputState { secure }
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

@MainActor
final class LockControllerTests: XCTestCase {
    private var input: FakeInput!, auth: FakeAuth!, locator: FakeLocator!, awake: FakeAwake!
    private var notice: FakeNotice!, system: FakeSystem!, timers: FakeTimers!
    private var controller: LockController!
    private var refused: [[LockBlocker]] = []
    private var released: [UnlockReason] = []
    private var clockNow = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        input = FakeInput(); auth = FakeAuth(); locator = FakeLocator(); awake = FakeAwake()
        notice = FakeNotice(); system = FakeSystem(); timers = FakeTimers()
        refused = []; released = []
        controller = LockController(input: input, auth: auth, locator: locator, awake: awake, notice: notice,
                                    system: system, scheduler: timers.scheduler, now: { [unowned self] in clockNow })
        controller.onRefused = { [unowned self] in refused.append($0) }
        controller.onReleased = { [unowned self] in released.append($0) }
    }

    private func lockAndPrompt() {
        controller.lock()
        input.press(.escape)
        XCTAssertEqual(controller.phase, .authenticating(attempt: 1))
    }

    /// The state after any lock ends: no tap, nothing held, no timers left.
    private func assertFullyReleased(_ reason: UnlockReason, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(controller.phase, .unlocked, file: file, line: line)
        XCTAssertEqual(released.last, reason, file: file, line: line)
        XCTAssertFalse(input.installed, "tap removed", file: file, line: line)
        XCTAssertEqual(input.mode, .passAll, file: file, line: line)
        XCTAssertFalse(awake.held, "Mac may sleep again", file: file, line: line)
        XCTAssertTrue(timers.entries.allSatisfy(\.cancelled), "no timer left running", file: file, line: line)
    }

    // MARK: Refusals

    func testNoAccessibilityMeansNoLock() {
        system.hasAccessibility = false
        controller.lock()
        XCTAssertEqual(refused, [[.noAccessibility]])
        XCTAssertEqual(controller.phase, .unlocked)
        XCTAssertEqual(input.starts, 0)
        XCTAssertFalse(awake.held)
    }

    /// No password on the account, or LocalAuthentication unusable: locking would strand the user.
    func testNoWayToAuthenticateMeansNoLock() {
        auth.problemText = "No password is set"
        controller.lock()
        XCTAssertEqual(refused, [[.cannotAuthenticate("No password is set")]])
        XCTAssertEqual(input.starts, 0)
    }

    func testSecureInputMeansNoLock() {
        system.secure = .on(owner: "Terminal")
        controller.lock()
        XCTAssertEqual(refused, [[.secureInput(owner: "Terminal")]])
        XCTAssertEqual(input.starts, 0)
    }

    func testATapThatWontStartUnlocksAtOnce() {
        input.startSucceeds = false
        controller.lock()
        XCTAssertEqual(released, [.tapLost])
        XCTAssertEqual(controller.phase, .unlocked)
        XCTAssertEqual(awake.holds, 0)
    }

    // MARK: The lock

    func testLockingBlocksKeepsAwakeAndWatches() {
        controller.lock()
        XCTAssertEqual(controller.phase, .locked)
        XCTAssertEqual(input.mode, .blockAll)
        XCTAssertTrue(awake.held)
        XCTAssertEqual(timers.live(LockTiming.watchdogInterval).count, 1)
        XCTAssertEqual(timers.live(LockTiming.userActivityInterval).count, 1)
        XCTAssertEqual(notice.shown, [Strings.lockedNotice])
        timers.fire(LockTiming.userActivityInterval)
        XCTAssertEqual(awake.nudges, 1)
    }

    func testTouchesShowTheMessageOnlyWhileLocked() {
        input.press(.touched)
        XCTAssertTrue(notice.shown.isEmpty, "unlocked")
        controller.lock()
        input.press(.touched)
        XCTAssertEqual(notice.shown, [Strings.lockedNotice, Strings.lockedNotice])
        input.press(.escape)
        input.press(.touched)
        XCTAssertEqual(notice.shown.count, 2, "not while the prompt is up")
    }

    // MARK: The prompt

    func testEscapeShowsThePromptWithNothingRoutedYet() {
        lockAndPrompt()
        XCTAssertEqual(auth.begins, 1)
        XCTAssertEqual(input.mode, .prompt)
        XCTAssertEqual(input.routing, PromptRouting.none, "nothing passes until the prompt's windows are found")
        XCTAssertEqual(timers.live(LockTiming.promptTimeout).count, 1)
        XCTAssertEqual(timers.live(LockTiming.routingInterval).count, 1)
    }

    func testSuccessUnlocksAndLetsEverythingGo() {
        lockAndPrompt()
        auth.answer(.success)
        assertFullyReleased(.authenticated)
    }

    func testEveryOtherAnswerStaysLocked() {
        for (outcome, text) in [(AuthOutcome.cancelled, Strings.lockedNotice), (.failed, Strings.stillLockedNotice),
                                (.unavailable(LAErrorCode.notInteractive), Strings.promptUnavailableNotice)] {
            try? setUpSync()
            lockAndPrompt()
            auth.answer(outcome)
            XCTAssertEqual(controller.phase, .locked, "\(outcome)")
            XCTAssertEqual(input.mode, .blockAll, "\(outcome)")
            XCTAssertTrue(input.installed)
            XCTAssertTrue(awake.held)
            XCTAssertEqual(notice.shown.last, text)
            XCTAssertTrue(released.isEmpty)
            XCTAssertEqual(timers.live(LockTiming.promptTimeout).count, 0, "the prompt's timers stop with it")
            XCTAssertEqual(timers.live(LockTiming.watchdogInterval).count, 1, "the lock's don't")
            input.press(.escape)
            XCTAssertEqual(auth.begins, 2, "Esc offers a new prompt")
        }
    }

    private func setUpSync() throws {
        input = FakeInput(); auth = FakeAuth(); locator = FakeLocator(); awake = FakeAwake()
        notice = FakeNotice(); system = FakeSystem(); timers = FakeTimers(); refused = []; released = []
        controller = LockController(input: input, auth: auth, locator: locator, awake: awake, notice: notice,
                                    system: system, scheduler: timers.scheduler, now: { [unowned self] in clockNow })
        controller.onRefused = { [unowned self] in refused.append($0) }
        controller.onReleased = { [unowned self] in released.append($0) }
    }

    func testAPromptLeftAloneTimesOutAndALateSuccessIsIgnored() {
        lockAndPrompt()
        timers.fire(LockTiming.promptTimeout)
        XCTAssertEqual(controller.phase, .locked)
        XCTAssertEqual(auth.cancels, 1, "the prompt is taken down")
        XCTAssertEqual(input.mode, .blockAll)
        auth.answer(.success)  // arrives after the timeout
        XCTAssertEqual(controller.phase, .locked)
        XCTAssertTrue(released.isEmpty)
    }

    func testEscapeDuringThePromptCancelsIt() {
        lockAndPrompt()
        input.press(.escape)
        XCTAssertEqual(controller.phase, .locked)
        XCTAssertEqual(auth.cancels, 1)
        auth.answer(.cancelled)
        XCTAssertEqual(controller.phase, .locked)
        input.press(.escape)
        XCTAssertEqual(controller.phase, .authenticating(attempt: 2))
        auth.answer(.success, prompt: 1)
        XCTAssertEqual(controller.phase, .authenticating(attempt: 2), "the first prompt's answer counts for nothing")
        auth.answer(.success, prompt: 2)
        assertFullyReleased(.authenticated)
    }

    func testTheMenuShowsTheSamePrompt() {
        controller.lock()
        controller.unlockChosen()
        XCTAssertEqual(auth.begins, 1)
        controller.unlockChosen()
        XCTAssertEqual(auth.begins, 1, "one prompt at a time")
    }

    func testRoutingFollowsThePromptAndPlacesThePointerOnce() {
        lockAndPrompt()
        let rect = CGRect(x: 600, y: 300, width: 420, height: 260)
        locator.current = PromptRouting(keyboardToPrompt: true, windows: [rect])
        timers.fire(LockTiming.routingInterval)
        XCTAssertEqual(input.mode, .prompt)
        XCTAssertEqual(input.routing, locator.current)
        timers.fire(LockTiming.routingInterval)
        XCTAssertEqual(locator.moves, [rect], "the pointer is put on the prompt once, not dragged back every tick")
        auth.answer(.failed)
        XCTAssertEqual(input.routing, PromptRouting.none, "nothing reaches the old prompt's place once it's gone")
    }

    // MARK: Interruptions

    func testSleepTakesThePromptDownAndStaysLocked() {
        lockAndPrompt()
        controller.systemWillSleep()
        XCTAssertEqual(controller.phase, .locked)
        XCTAssertEqual(auth.cancels, 1)
        XCTAssertTrue(input.installed)
    }

    /// While another user has the screen, or the macOS lock screen is up, the tap passes everything:
    /// that screen needs the keyboard and is itself the stronger lock. Latch is locked again when the
    /// session comes back.
    func testAnotherUserOrTheLockScreenGetTheKeyboard() {
        lockAndPrompt()
        controller.session(active: false)
        XCTAssertEqual(controller.phase, .locked)
        XCTAssertEqual(auth.cancels, 1)
        XCTAssertEqual(input.mode, .passAll)
        controller.session(active: true)
        XCTAssertEqual(input.mode, .blockAll)

        controller.screen(locked: true)
        XCTAssertEqual(input.mode, .passAll)
        input.press(.touched)
        XCTAssertFalse(notice.shown.dropFirst().contains(Strings.lockedNotice), "no message over the lock screen")
        controller.screen(locked: false)
        XCTAssertEqual(input.mode, .blockAll)
        XCTAssertEqual(controller.phase, .locked, "still locked after the Mac's own unlock")
    }

    // MARK: Review round (24 Dec)

    func testTheWatchdogSendsTheHeartbeat() {
        controller.lock()
        let before = input.beats
        timers.fire(LockTiming.watchdogInterval)
        XCTAssertEqual(input.beats, before + 1)
    }

    /// A missed "session became active" notification must not leave later locks passing everything.
    func testTheSessionIsReadAgainWhenLocking() {
        controller.session(active: false)   // switched out…
        controller.lock()                    // …and back, but the notification never came
        XCTAssertEqual(input.mode, .blockAll)
        system.sessionOnConsole = false
        timers.fire(LockTiming.watchdogInterval)
        XCTAssertEqual(input.mode, .passAll, "the watchdog notices a switch out too")
        system.sessionOnConsole = true
        timers.fire(LockTiming.watchdogInterval)
        XCTAssertEqual(input.mode, .blockAll)
    }

    /// A fresh "screen is locked" notification isn't undone by a session dictionary that lags.
    func testALockNoticeOutweighsALaggingDictionaryForAFewSeconds() {
        controller.lock()
        controller.screen(locked: true)
        system.screenIsLocked = false
        clockNow += 2
        timers.fire(LockTiming.watchdogInterval)
        XCTAssertEqual(input.mode, .passAll, "within the grace period")
        clockNow += LockController.lockNoticeGrace
        timers.fire(LockTiming.watchdogInterval)
        XCTAssertEqual(input.mode, .blockAll, "after it, the dictionary wins")
    }

    func testWithoutTheDictionaryOnlyNotificationsCount() {
        system.screenIsLocked = nil
        controller.lock()
        controller.screen(locked: true)
        clockNow += 60
        timers.fire(LockTiming.watchdogInterval)
        XCTAssertEqual(input.mode, .passAll)
        controller.screen(locked: false)
        XCTAssertEqual(input.mode, .blockAll)
    }

    func testEachPromptStartsTheLocatorAfresh() {
        lockAndPrompt()
        input.press(.escape)
        input.press(.escape)
        XCTAssertEqual(locator.starts, 2)
    }

    func testUpdateAlertsAreNeverShownWhileLocked() {
        var phase = LockPhase.locked
        let prompts = AlertPrompts(suppressed: { phase != .unlocked })
        XCTAssertFalse(prompts.offer(FakeBackend().release, current: AppVersion("0.1.0")), "an offer while locked is Not Now")
        prompts.inform("title", "text")  // would hang the test in runModal if it were shown
        phase = .authenticating(attempt: 1)
        XCTAssertFalse(prompts.offer(FakeBackend().release, current: AppVersion("0.1.0")))
    }

    func testAMissedScreenUnlockedNoticeDoesntWeakenTheNextLock() {
        controller.screen(locked: true)    // the Mac's lock screen, while Latch is unlocked
        system.screenIsLocked = false      // unlocked again, but the notice never came
        clockNow += 30
        controller.lock()
        XCTAssertEqual(input.mode, .blockAll)
    }

    func testTheWatchdogNoticesTheLockScreenToo() {
        controller.lock()
        system.screenIsLocked = true
        timers.fire(LockTiming.watchdogInterval)
        XCTAssertEqual(input.mode, .passAll)
        system.screenIsLocked = false
        timers.fire(LockTiming.watchdogInterval)
        XCTAssertEqual(input.mode, .blockAll)
    }

    // MARK: Things breaking

    func testAccessWithdrawnWhileLockedLetsGo() {
        lockAndPrompt()
        system.hasAccessibility = false
        timers.fire(LockTiming.watchdogInterval)
        assertFullyReleased(.accessLost)
        XCTAssertGreaterThanOrEqual(auth.cancels, 1)
    }

    func testADisabledTapIsRevivedOrTheLockEnds() {
        controller.lock()
        input.working = false
        timers.fire(LockTiming.watchdogInterval)
        XCTAssertEqual(input.revives, 1)
        XCTAssertEqual(controller.phase, .locked, "revived")
        input.working = false
        input.reviveSucceeds = false
        timers.fire(LockTiming.watchdogInterval)
        assertFullyReleased(.tapLost)
    }

    func testQuittingLetsGo() {
        lockAndPrompt()
        controller.quit()
        assertFullyReleased(.quitting)
    }

    func testTheDebugDeadlineLetsGoWhateverTheState() {
        lockAndPrompt()
        controller.debugDeadline()
        assertFullyReleased(.debugDeadline)
        controller.debugDeadline()
        XCTAssertEqual(released, [.debugDeadline], "once")
    }

    func testNothingHappensWhileUnlocked() {
        for f in [{ self.controller.watchdogTick() }, { self.controller.systemWillSleep() }, { self.controller.quit() },
                  { self.controller.routingTick() }, { self.input.press(.escape) }] {
            f()
        }
        XCTAssertEqual(controller.phase, .unlocked)
        XCTAssertEqual(auth.begins, 0)
        XCTAssertTrue(released.isEmpty)
        XCTAssertEqual(input.starts, 0)
    }
}
