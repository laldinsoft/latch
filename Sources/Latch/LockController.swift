import AppKit
import LatchCore

// What the controller needs from the outside. The real ones touch the event tap, LocalAuthentication,
// power management and the screen; the tests use stand-ins, so no test installs a tap or shows a prompt.

@MainActor
protocol InputBlocking: AnyObject {
    /// Installs the tap. False, changing nothing, when it can't be created.
    func start() -> Bool
    func stop()
    /// Installed and enabled.
    var isWorking: Bool { get }
    /// Switches a tap that macOS disabled back on. False if it stays off.
    func revive() -> Bool
    /// `generation` is stamped on every signal the tap sends, so the controller can drop signals
    /// captured before a session change (QA A1). `clickUnlocks`: a click asks for the prompt.
    func apply(_ mode: TapMode, _ routing: PromptRouting, generation: Int, clickUnlocks: Bool)
    /// Checks that the tap really sees and drops keys and the mouse; answers on the main actor.
    func checkCoverage(_ done: @escaping @MainActor (Coverage) -> Void)
    var onSignal: ((InputDecision.Signal, Int) -> Void)? { get set }
    /// The tap let input through because the main thread was silent for this many seconds.
    var onStallEnded: ((TimeInterval) -> Void)? { get set }
}

@MainActor
protocol Authenticating: AnyObject {
    /// Nil when macOS can ask for owner authentication; otherwise why not. Shows nothing.
    func problem() -> String?
    /// Shows the system prompt. `completion` runs once, on the main actor.
    func begin(_ completion: @escaping @MainActor (AuthOutcome) -> Void)
    /// Takes the prompt down if it is up; its completion then reports a cancel.
    func cancel()
}

@MainActor
protocol PromptLocating: AnyObject {
    /// A new prompt is about to show.
    func promptStarted()
    /// Where the one prompt window is and whether it has the keyboard, right now.
    func routing(validUntil: UInt64) -> PromptRouting
    func pointerLocation() -> CGPoint?
    /// Puts the pointer inside the prompt, so it can be clicked.
    func movePointer(into rect: CGRect)
}

@MainActor
protocol AwakeHolding: AnyObject {
    /// True if every assertion is held.
    @discardableResult func hold() -> Bool
    func release()
    /// Tells macOS the user is active, so the screen saver stays away; retries anything that failed.
    func nudge()
    var isHolding: Bool { get }
}

@MainActor
protocol LockNoticing: AnyObject {
    /// A short message that fades.
    func show(_ text: String)
    /// A message that stays until cleared.
    func showWarning(_ text: String)
    func clearWarning()
    func hide()
}

@MainActor
protocol LockScreenLocking: AnyObject {
    /// Asks macOS to show its lock screen now. False if Latch can't ask (the call is private and may
    /// be missing). Success is only believed once the desktop reads as locked.
    func lockScreen() -> Bool
}

enum SecureInputState: Equatable {
    case off
    /// `isPrompt`: the holder is the unlock prompt itself.
    case on(owner: String?, isPrompt: Bool)
}

/// The session dictionary at one moment; nil fields when unreadable.
struct SessionReading: Equatable {
    var onConsole: Bool?
    var loginDone: Bool?
    var screenLockKey: Bool?
}

@MainActor
protocol SystemStateReading: AnyObject {
    var hasAccessibility: Bool { get }
    func secureInput() -> SecureInputState
    func session() -> SessionReading
}

/// Timers, replaceable in tests. Each returns a function that cancels it.
struct Scheduler {
    var repeating: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> () -> Void
    var once: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> () -> Void

    /// Common run-loop modes, so the lock's timers keep running while a menu is tracked or an alert
    /// is modal (a default-mode timer would wait for it to close).
    static let live = Scheduler(
        repeating: { interval, body in
            let t = Timer(timeInterval: interval, repeats: true) { _ in MainActor.assumeIsolated { body() } }
            t.tolerance = interval / 10
            RunLoop.main.add(t, forMode: .common)
            return { t.invalidate() }
        },
        once: { interval, body in
            let t = Timer(timeInterval: interval, repeats: false) { _ in MainActor.assumeIsolated { body() } }
            RunLoop.main.add(t, forMode: .common)
            return { t.invalidate() }
        })
}

/// Clocks and the "is an alert or menu open" check, replaceable in tests.
struct Environment {
    var now: () -> Date = Date.init
    /// Seconds, counting sleep, never set back.
    var monotonic: () -> TimeInterval = { TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000 }
    /// The tap's clock for routing validity (CLOCK_UPTIME_RAW, ns).
    var uptime: () -> UInt64 = { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
    /// An alert, a modal session or a tracking menu is running its own loop on the main thread.
    var isBusy: @MainActor () -> Bool = {
        NSApp.modalWindow != nil || (RunLoop.current.currentMode.map { $0 != .default } ?? false)
    }
    /// Runs the block once the main run loop is back in its default mode: no alert, no open menu.
    var whenIdle: @MainActor (@escaping @MainActor () -> Void) -> Void = { block in
        RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated { block() } }
    }
}

/// Locks and unlocks. The phases come from `LockMachine`; this class carries out its actions and
/// feeds it what happens: Esc, the prompt's answer, sleep, user switches, the macOS lock screen,
/// and the watchdog's checks on the tap, coverage and Accessibility access.
///
/// It says "Locked" only for what is true (QA L1, L4): `protection` is `.on` only once the tap has
/// been seen to drop keys and the mouse on an active desktop.
@MainActor
final class LockController {
    private(set) var machine = LockMachine()
    private let input: InputBlocking
    private let auth: Authenticating
    private let locator: PromptLocating
    private let awake: AwakeHolding
    private let notice: LockNoticing
    private let system: SystemStateReading
    private let lockScreen: LockScreenLocking
    private let scheduler: Scheduler
    private let env: Environment

    private(set) var desktop: DesktopState = .active
    private(set) var protection: Protection = .off
    /// Bumped whenever the desktop changes or a lock starts or ends; signals from earlier generations
    /// are dropped.
    private(set) var generation = 0
    private var screenNotice: ScreenNotice?
    private var sessionNotice: SessionNotice?
    private var screenLockKeySeen = false

    private(set) var routing = PromptRouting.none
    private var promptWindow: CGRect?
    /// The current prompt was found on screen at least once (a window or the keyboard).
    private var promptSeen = false
    private var promptDeadline: TimeInterval = 0
    private var coverageToken = 0
    /// The coverage that failed, for the alert after a `.notCovered` release.
    private(set) var lastCoverage = Coverage.full
    /// When the last prompt ended (monotonic): its own secure input can linger a moment, so no
    /// coverage check runs just after it.
    private var promptEndedAt: TimeInterval = -.infinity
    static let quietAfterPrompt: TimeInterval = 1.5
    /// A lock asked for inside an alert or menu, waiting for it to close (monotonic time of the ask).
    private var deferredLockAt: TimeInterval?
    /// A lock still waiting this long after it was asked for is dropped, not done.
    static let deferredLockLimit: TimeInterval = 2
    private var cancelWatchdog: (() -> Void)?
    private var cancelActivity: (() -> Void)?
    private var cancelCoverage: (() -> Void)?
    private var cancelRouting: (() -> Void)?
    private var cancelPromptTimeout: (() -> Void)?
    private var cancelHandOver: (() -> Void)?

    var onPhaseChange: ((LockPhase) -> Void)?
    var onProtectionChange: ((Protection) -> Void)?
    var onRefused: (([LockBlocker]) -> Void)?
    var onReleased: ((UnlockReason) -> Void)?

    init(input: InputBlocking, auth: Authenticating, locator: PromptLocating, awake: AwakeHolding,
         notice: LockNoticing, system: SystemStateReading, lockScreen: LockScreenLocking,
         scheduler: Scheduler = .live, environment: Environment = Environment()) {
        self.input = input; self.auth = auth; self.locator = locator; self.awake = awake
        self.notice = notice; self.system = system; self.lockScreen = lockScreen
        self.scheduler = scheduler; self.env = environment
        self.input.onSignal = { [weak self] signal, generation in self?.received(signal, generation: generation) }
        self.input.onStallEnded = { [weak self] seconds in self?.stallEnded(seconds) }
    }

    var phase: LockPhase { machine.phase }
    var isEngaged: Bool { machine.isEngaged }

    /// The mode the tap is in now: the machine's, but only on an active desktop.
    var effectiveTapMode: TapMode { desktop.isActive ? machine.tapMode : .passAll }

    // MARK: Requests

    /// The checks that must pass before locking: without any of them there would be a way
    /// round the lock, or no way out of it.
    func preflight() -> [LockBlocker] {
        refreshDesktop()
        var blockers: [LockBlocker] = []
        if !system.hasAccessibility { blockers.append(.noAccessibility) }
        if let why = auth.problem() { blockers.append(.cannotAuthenticate(why)) }
        if case .on(let owner, _) = system.secureInput() { blockers.append(.secureInput(owner: owner)) }
        switch desktop {
        case .active: break
        case .screenLocked: blockers.append(.desktopNotConfirmed("the Mac's lock screen is up"))
        case .away: blockers.append(.desktopNotConfirmed("another user has the screen"))
        case .unknown(let why): blockers.append(.desktopNotConfirmed(why))
        }
        return blockers
    }

    /// The shortcut or the menu. Never from inside an alert or an open menu (QA L5): then it waits
    /// until that has closed, and checks everything again.
    func lock() {
        guard !machine.isEngaged else { return }
        if env.isBusy() {
            // One waiting request at most; it is done only if the alert or menu closes soon after.
            guard deferredLockAt == nil else { return }
            NSLog("Latch: lock requested inside an alert or menu; waiting until it closes")
            deferredLockAt = env.monotonic()
            env.whenIdle { [weak self] in
                guard let self, let at = self.deferredLockAt else { return }
                self.deferredLockAt = nil
                guard self.env.monotonic() - at <= Self.deferredLockLimit else {
                    NSLog("Latch: a lock asked for inside an alert or menu waited too long; dropped")
                    return
                }
                self.lock()
            }
            return
        }
        perform(machine.handle(.lockRequested(blockers: preflight())))
    }

    func unlockChosen() {
        refreshDesktop()
        guard desktop.isActive else { return }
        perform(machine.handle(.unlockChosen))
    }

    /// Latch is exiting: let go of everything now.
    func quit() { perform(machine.handle(.mustRelease(.quitting))) }
    func debugDeadline() { perform(machine.handle(.mustRelease(.debugDeadline))) }

    private func received(_ signal: InputDecision.Signal, generation captured: Int) {
        // A signal from before a session change, a lock or an unlock means nothing now.
        guard captured == generation else {
            NSLog("Latch: dropped a %@ from an earlier session state", String(describing: signal))
            return
        }
        refreshDesktop()
        guard desktop.isActive, machine.isEngaged else { return }
        switch signal {
        case .escape:
            perform(machine.handle(.escapePressed))
        case .touched:
            if machine.phase == .locked, protection == .on { notice.show(Strings.lockedNotice) }
        }
    }

    private func stallEnded(_ seconds: TimeInterval) {
        guard machine.isEngaged else { return }
        NSLog("Latch: the main thread didn't answer for %.1f s; the tap let input through meanwhile", seconds)
        notice.show(Strings.stalledNotice(seconds: Int(seconds.rounded())))
    }

    // MARK: What the system tells us

    func systemWillSleep() { perform(machine.handle(.interrupted)) }

    /// From `NSWorkspace.sessionDidResignActive` / `…DidBecomeActive`.
    func session(active: Bool) {
        sessionNotice = SessionNotice(active: active, at: env.monotonic())
        refreshDesktop()
    }

    /// From the distributed notifications `com.apple.screenIsLocked` / `…Unlocked`.
    func screen(locked: Bool) {
        screenNotice = locked ? .locked(env.monotonic()) : .unlocked(env.monotonic())
        refreshDesktop()
    }

    /// Reads the desktop's state and acts on any change.
    func refreshDesktop() {
        let s = system.session()
        if s.screenLockKey == true { screenLockKeySeen = true }
        let new = Desktop.state(DesktopEvidence(onConsole: s.onConsole, loginDone: s.loginDone, screenLockKey: s.screenLockKey,
                                                screenLockKeySeen: screenLockKeySeen, screenNotice: screenNotice,
                                                sessionNotice: sessionNotice, now: env.monotonic()))
        guard new != desktop else { return }
        let wasActive = desktop.isActive
        desktop = new
        generation += 1
        NSLog("Latch: desktop %@", String(describing: new))
        guard machine.isEngaged else { return }
        if !new.isActive {
            if machine.handingOver, new == .screenLocked {
                perform(machine.handle(.lockScreenConfirmed))
                return
            }
            perform(machine.handle(.interrupted))
            awake.release()
            notice.hide()
            notice.clearWarning()
            // Not blocking, so never "Locked" or "handing over", whatever else is going on.
            setProtection(.paused(new))
            applyMode()
        } else if !wasActive {
            // Back on an active desktop: block again, and say so only once it's checked.
            awake.hold()
            setProtection(machine.handingOver ? .handingOver : .checking)
            applyMode()
            // Just after a prompt, the next coverage tick checks instead.
            if canCheckCoverageNow { verifyCoverage() }
        }
    }

    /// Once a second while engaged.
    func watchdogTick() {
        guard machine.isEngaged else { return }
        if !system.hasAccessibility {
            perform(machine.handle(.mustRelease(.accessLost)))
            return
        }
        if !input.isWorking {
            guard input.revive() else {
                perform(machine.handle(.mustRelease(.tapLost)))
                return
            }
            NSLog("Latch: the tap was off and is back on; checking it again")
            if desktop.isActive, !machine.handingOver {
                setProtection(.checking)
                applyMode()
                // During a prompt (or just after) the next quiet coverage tick checks instead.
                if canCheckCoverageNow { verifyCoverage() }
            }
        }
        refreshDesktop()
        guard machine.isEngaged, desktop.isActive, machine.phase == .locked, !machine.handingOver else { return }
        // Keystrokes into another app's secure field bypass every tap (TN2150): say so on screen,
        // and let a click ask for the prompt, since Esc can't reach Latch then.
        switch system.secureInput() {
        case .on(let owner, false):
            if protection != .typingLeaks(owner: owner) {
                NSLog("Latch: secure input turned on while locked (%@): its keystrokes bypass the lock", owner ?? "unknown app")
                setProtection(.typingLeaks(owner: owner))
                notice.showWarning(Strings.typingLeaksNotice(owner))
                applyMode()
            }
        case .off, .on(_, true):
            if case .typingLeaks = protection {
                notice.clearWarning()
                setProtection(.checking)
                applyMode()
                if canCheckCoverageNow { verifyCoverage() }
            }
        }
    }

    /// Coverage checks run only while locked with no prompt up, and not just after one: the prompt's
    /// own secure input hides the probe's keys.
    private var canCheckCoverageNow: Bool {
        machine.phase == .locked && desktop.isActive && !machine.handingOver
            && env.monotonic() - promptEndedAt >= Self.quietAfterPrompt
    }

    /// Every few seconds while blocking: are keys and the mouse still reaching the tap?
    private func coverageTick() {
        guard canCheckCoverageNow, [.on, .unverified, .checking].contains(protection) else { return }
        verifyCoverage()
    }

    /// A few times a second while the prompt is up.
    func routingTick() {
        guard machine.isPrompting, desktop.isActive else { return }
        routing = locator.routing(validUntil: env.uptime() + PromptRouting.lifetime)
        if !routing.isEmpty { promptSeen = true }
        // Follow the prompt: when it appears or moves, put the pointer on it if it isn't already.
        if let window = routing.window, window != promptWindow {
            promptWindow = window
            if let p = locator.pointerLocation(), window.contains(p) {} else { locator.movePointer(into: window) }
        }
        applyMode()
    }

    func promptTimedOut(attempt: Int) {
        perform(machine.handle(.promptTimedOut(attempt: attempt, wasUsable: promptSeen)))
    }

    private func authFinished(attempt: Int, _ outcome: AuthOutcome) {
        guard case .authenticating(let n) = machine.phase, n == attempt else { return }
        // A success counts only for a prompt still within its time, on the desktop it was asked on
        // (QA A1). Read the desktop now, not at the next poll.
        refreshDesktop()
        guard case .authenticating(let still) = machine.phase, still == attempt else { return }
        if env.monotonic() > promptDeadline {
            NSLog("Latch: an answer came after the prompt's time was up; ignored")
            promptTimedOut(attempt: attempt)
            return
        }
        perform(machine.handle(.authFinished(attempt: attempt, outcome)))
    }

    // MARK: Actions

    private func perform(_ action: LockAction) {
        switch action {
        case .none:
            return
        case .refuse(let blockers):
            onRefused?(blockers)
            return
        case .engage:
            engage()
        case .showPrompt(let attempt):
            showPrompt(attempt)
        case .dismissPrompt:
            endPrompt()
            auth.cancel()
            applyMode()
            reshowWarning()
        case .promptEnded(let outcome):
            endPrompt()
            applyMode()
            switch outcome {
            case .cancelled, .success: notice.show(Strings.lockedNotice)
            case .failed: notice.show(Strings.stillLockedNotice)
            case .unavailable: notice.show(Strings.promptUnavailableNotice)
            }
            reshowWarning()
        case .handOver:
            handOver()
        case .handOverFailed:
            cancelHandOver?(); cancelHandOver = nil
            if desktop.isActive {
                // Blocking again as before, said only once checked.
                setProtection(.checking)
                applyMode()
                notice.show(Strings.handOverFailedNotice)
                if canCheckCoverageNow { verifyCoverage() }
            } else {
                setProtection(.paused(desktop))
                applyMode()
            }
        case .release(let reason):
            release(reason)
        }
        onPhaseChange?(machine.phase)
    }

    private func engage() {
        guard input.start() else {
            // No tap, so nothing was ever blocked.
            perform(machine.handle(.mustRelease(.tapLost)))
            return
        }
        generation += 1
        setProtection(.checking)
        applyMode()
        if !awake.hold() { NSLog("Latch: couldn't hold every keep-awake assertion; retrying every 30 s") }
        cancelWatchdog = scheduler.repeating(LockTiming.watchdogInterval) { [weak self] in self?.watchdogTick() }
        cancelActivity = scheduler.repeating(LockTiming.userActivityInterval) { [weak self] in
            guard let self, self.desktop.isActive else { return }
            self.awake.nudge()
        }
        // Checked again every few seconds for as long as the lock lasts (each tick decides whether
        // it can check now).
        cancelCoverage = scheduler.repeating(LockTiming.coverageInterval) { [weak self] in self?.coverageTick() }
        // Nothing says "Locked" until the tap is seen to drop keys and the mouse.
        verifyCoverage(atLock: true)
    }

    /// Checks coverage, and says "Locked" only when it's seen.
    /// - At lock time, a failure ends the lock at once (`.notCovered`): it was never announced.
    /// - Later, a failure never ends it (review round 2): a slow check, or the prompt's lingering
    ///   secure input, would otherwise be a way to unlock without authenticating. The lock stays, says
    ///   it can't confirm the keyboard, lets a click open the prompt, and is checked again.
    private func verifyCoverage(atLock: Bool = false) {
        coverageToken += 1
        let token = coverageToken
        let generationAtStart = generation
        input.checkCoverage { [weak self] coverage in
            guard let self, token == self.coverageToken, generationAtStart == self.generation,
                  self.machine.isEngaged, self.desktop.isActive else { return }
            if coverage.isFull {
                if self.protection == .unverified { self.notice.clearWarning() }
                if self.protection == .checking || self.protection == .unverified { self.setProtection(.on) }
                if atLock { self.notice.show(Strings.lockedNotice) }
                self.applyMode()
                return
            }
            NSLog("Latch: coverage check failed (keyboard %@, mouse %@)", "\(coverage.keyboard)", "\(coverage.mouse)")
            if atLock {
                self.lastCoverage = coverage
                self.perform(self.machine.handle(.mustRelease(.notCovered)))
                return
            }
            guard self.machine.phase == .locked, !self.machine.handingOver else { return }
            if !coverage.keyboard, case .on(let owner, false) = self.system.secureInput() {
                // Explained: another app's secure input. Stay locked, say so, let a click unlock.
                self.setProtection(.typingLeaks(owner: owner))
                self.notice.showWarning(Strings.typingLeaksNotice(owner))
            } else if self.protection != .unverified {
                self.setProtection(.unverified)
                self.notice.showWarning(Strings.unverifiedNotice)
            }
            self.applyMode()
        }
    }

    private func showPrompt(_ attempt: Int) {
        routing = .none
        promptWindow = nil
        promptSeen = false
        promptDeadline = env.monotonic() + LockTiming.promptTimeout
        locator.promptStarted()
        notice.hide()
        // Prompt mode with no prompt found yet: nothing passes until its window is seen.
        applyMode()
        cancelRouting = scheduler.repeating(LockTiming.routingInterval) { [weak self] in self?.routingTick() }
        cancelPromptTimeout = scheduler.once(LockTiming.promptTimeout) { [weak self] in self?.promptTimedOut(attempt: attempt) }
        auth.begin { [weak self] outcome in self?.authFinished(attempt: attempt, outcome) }
    }

    private func endPrompt() {
        if machine.isEngaged { promptEndedAt = env.monotonic() }
        cancelRouting?(); cancelRouting = nil
        cancelPromptTimeout?(); cancelPromptTimeout = nil
        routing = .none
        promptWindow = nil
    }

    /// Prompts keep failing to show or be usable (QA L2). Ask macOS for its lock screen; let go only
    /// once the desktop reads as locked, which `refreshDesktop` reports as `.lockScreenConfirmed`.
    private func handOver() {
        endPrompt()
        auth.cancel()
        setProtection(.handingOver)
        applyMode()
        notice.show(Strings.handingOverNotice)
        NSLog("Latch: prompts failed %d times in a row; asking macOS to lock the screen", LockMachine.unusablePromptLimit)
        guard lockScreen.lockScreen() else {
            NSLog("Latch: couldn't ask macOS to lock the screen")
            perform(machine.handle(.handOverFailed))
            return
        }
        cancelHandOver = scheduler.once(LockTiming.handOverTimeout) { [weak self] in
            guard let self, self.machine.handingOver else { return }
            NSLog("Latch: the macOS lock screen wasn't confirmed in time")
            self.perform(self.machine.handle(.handOverFailed))
        }
        refreshDesktop()
    }

    private func release(_ reason: UnlockReason) {
        endPrompt()
        auth.cancel()
        for cancel in [cancelWatchdog, cancelActivity, cancelCoverage, cancelHandOver] { cancel?() }
        cancelWatchdog = nil; cancelActivity = nil; cancelCoverage = nil; cancelHandOver = nil
        generation += 1
        input.apply(.passAll, .none, generation: generation, clickUnlocks: false)
        input.stop()
        awake.release()
        notice.hide()
        notice.clearWarning()
        setProtection(.off)
        onReleased?(reason)
    }

    /// The prompt hid the warning; if it still applies, it comes back.
    private func reshowWarning() {
        switch protection {
        case .typingLeaks(let owner): notice.showWarning(Strings.typingLeaksNotice(owner))
        case .unverified: notice.showWarning(Strings.unverifiedNotice)
        default: break
        }
    }

    private func setProtection(_ p: Protection) {
        guard p != protection else { return }
        protection = p
        onProtectionChange?(p)
    }

    private func applyMode() {
        input.apply(effectiveTapMode, machine.isPrompting ? routing : .none, generation: generation,
                    clickUnlocks: protection.clickUnlocks)
    }
}
