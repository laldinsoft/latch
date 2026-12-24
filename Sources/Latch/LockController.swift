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
    /// How many times the tap switched itself back on from its own callback, between watchdog ticks.
    var revivals: Int { get }
    /// `generation` is stamped on every signal the tap sends, so the controller can drop signals
    /// captured before a session change, a sleep, a lock or an unlock. `clickUnlocks`: a click asks
    /// for the prompt.
    func apply(_ mode: TapMode, _ routing: PromptRouting, generation: Int, clickUnlocks: Bool)
    /// What the system's tap list reports for this tap; nil if it isn't there.
    func inspect() -> TapReport?
    var onSignal: ((InputDecision.Signal, Int) -> Void)? { get set }
    /// The tap let input through because the main thread was silent; seconds since its last beat.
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
    /// A new prompt is about to show: windows already on screen now aren't it.
    func promptStarted()
    /// Where the one prompt window is, right now.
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

enum SecureInputState: Equatable {
    case off
    /// `isPrompt`: the holder is the system's authentication interface. That alone doesn't make it
    /// Latch's prompt: another app's dialog is drawn by the same process (QA L4, round 3).
    case on(owner: String?, isPrompt: Bool, pid: Int32? = nil)
}

@MainActor
protocol SystemStateReading: AnyObject {
    var hasAccessibility: Bool { get }
    func secureInput() -> SecureInputState
    /// A fresh reading of the session and the frontmost app.
    func reading() -> DesktopReading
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
/// feeds it what happens: Esc, the prompt's answer, sleep, user switches, the macOS lock screen, and
/// the watchdog's checks on the tap and Accessibility access.
///
/// It says "Locked" only for what is true: `protection` is `.on` only while the tap is installed, was
/// reported covering keys and the mouse, and this desktop is the one on screen.
@MainActor
final class LockController {
    private(set) var machine = LockMachine()
    private let input: InputBlocking
    private let auth: Authenticating
    private let locator: PromptLocating
    private let awake: AwakeHolding
    private let notice: LockNoticing
    private let system: SystemStateReading
    private let scheduler: Scheduler
    private let env: Environment

    private(set) var tracker = DesktopTracker()
    private(set) var protection: Protection = .off
    /// Bumped by every desktop change, sleep, lock and unlock. Signals and waiting lock requests from
    /// an earlier generation are dropped.
    private(set) var generation = 0
    /// One lock asked for inside an alert or menu: when it was asked for, and in which generation.
    private var pendingLock: (at: TimeInterval, generation: Int)?

    /// A return to blocking being read back: the try, what a final failure means, and whether success
    /// says "Locked" (only at lock time).
    private var verifying: (attempt: Int, failure: UnlockReason, announce: Bool)?
    private var cancelVerify: (() -> Void)?
    /// The tap's own revivals already read back.
    private var revivalsChecked = 0

    private(set) var routing = PromptRouting.none
    /// Prompt lookups in a row at which a secure-input holder didn't match the prompt's window.
    private var unmatchedLookups = 0
    private var promptWindow: CGRect?
    private var promptDeadline: TimeInterval = 0
    /// What the tap list reported when a lock was refused as `.notCovered`, for the alert.
    private(set) var lastCoverage = Coverage.full
    private var cancelWatchdog: (() -> Void)?
    private var cancelActivity: (() -> Void)?
    private var cancelRouting: (() -> Void)?
    private var cancelPromptTimeout: (() -> Void)?

    var onPhaseChange: ((LockPhase) -> Void)?
    var onProtectionChange: ((Protection) -> Void)?
    var onRefused: (([LockBlocker]) -> Void)?
    var onReleased: ((UnlockReason) -> Void)?

    init(input: InputBlocking, auth: Authenticating, locator: PromptLocating, awake: AwakeHolding,
         notice: LockNoticing, system: SystemStateReading, scheduler: Scheduler = .live, environment: Environment = Environment()) {
        self.input = input; self.auth = auth; self.locator = locator; self.awake = awake
        self.notice = notice; self.system = system; self.scheduler = scheduler; self.env = environment
        self.input.onSignal = { [weak self] signal, generation in self?.received(signal, generation: generation) }
        self.input.onStallEnded = { [weak self] seconds in self?.stallEnded(seconds) }
    }

    var phase: LockPhase { machine.phase }
    var isEngaged: Bool { machine.isEngaged }
    var desktop: DesktopState { tracker.state }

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
        if case .on(let owner, _, _) = system.secureInput() { blockers.append(.secureInput(owner: owner)) }
        switch desktop {
        case .active: break
        case .screenLocked: blockers.append(.desktopNotConfirmed("the Mac's lock screen is up"))
        case .away: blockers.append(.desktopNotConfirmed("another user has the screen"))
        case .unknown(let why): blockers.append(.desktopNotConfirmed(why))
        }
        return blockers
    }

    /// The shortcut or the menu. `requestedAt` is the moment of the click or key press.
    ///
    /// Never locks from inside an alert or an open menu: the one request waits until that closes, and
    /// is done only if that happens within 2 s of the press and nothing has changed meanwhile (no
    /// sleep, session change, lock or unlock).
    ///
    /// While engaged but unable to tell whether the desktop is back, asking to lock says it is.
    func lock(requestedAt: TimeInterval? = nil) {
        let at = requestedAt ?? env.monotonic()
        if machine.isEngaged {
            if case .paused(.unknown) = protection {
                tracker.confirmDesktop()
                refreshDesktop()
            }
            return
        }
        // Only read here, so any sign in this reading is recorded; nothing is confirmed until the
        // request is acted on (QA, 0.1.0).
        refreshDesktop()
        if env.isBusy() {
            guard pendingLock == nil else { return }
            NSLog("Latch: lock requested inside an alert or menu; waiting until it closes")
            pendingLock = (at, generation)
            env.whenIdle { [weak self] in self?.retryPendingLock() }
            return
        }
        pendingLock = nil
        confirmDesktopByRequest()
        perform(machine.handle(.lockRequested(blockers: preflight())))
    }

    /// A lock-screen spell that lingers because the "unlocked" notice was missed, while not locked: the
    /// request stands for the desktop, as Block Again does while locked (QA round 5), but only with no
    /// sign of a lock screen or a session change in the last 5 s and a clear reading now (QA, 0.1.0).
    /// Otherwise the request is refused as before. Refusing once too often is fine; blocking a login
    /// screen is not.
    private func confirmDesktopByRequest() {
        refreshDesktop()
        guard tracker.inSpell else { return }
        if tracker.confirmByRequest(system.reading(), at: env.monotonic()) {
            NSLog("Latch: a lock asked for with a clear desktop ends a lingering lock-screen spell")
            refreshDesktop()
        }
    }

    private func retryPendingLock() {
        guard let pending = pendingLock else { return }
        guard pending.generation == generation, env.monotonic() - pending.at <= LockTiming.deferredLockLimit,
              !machine.isEngaged else {
            NSLog("Latch: a lock asked for inside an alert or menu is out of date; dropped")
            pendingLock = nil
            return
        }
        if env.isBusy() {
            // Still busy: the same request, with its original time, waits again.
            env.whenIdle { [weak self] in self?.retryPendingLock() }
            return
        }
        pendingLock = nil
        // Checked the same way as a direct request, now, when it is acted on.
        confirmDesktopByRequest()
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
        // A signal from before a sleep, a session change, a lock or an unlock means nothing now.
        guard captured == generation else {
            NSLog("Latch: dropped a %@ from an earlier state", String(describing: signal))
            return
        }
        refreshDesktop()
        guard desktop.isActive, machine.isEngaged else { return }
        switch signal {
        case .escape:
            perform(machine.handle(.escapePressed))
        case .touched:
            if machine.phase == .locked { showIfBlocking(Strings.lockedNotice) }
        }
    }

    private func stallEnded(_ seconds: TimeInterval) {
        guard machine.isEngaged else { return }
        NSLog("Latch: the main thread didn't answer for %.1f s; the tap let input through for part of it", seconds)
        notice.show(Strings.stalledNotice(seconds: Int(seconds.rounded())))
    }

    /// "Locked" is said only when it is true at this moment (QA round 2, item 8).
    private var blockingConfirmed: Bool {
        machine.phase == .locked && desktop.isActive && protection == .on && input.isWorking
    }

    private func showIfBlocking(_ text: String) {
        if blockingConfirmed { notice.show(text) }
    }

    // MARK: What the system tells us

    func systemWillSleep() {
        // An Esc or a lock request from before the sleep is stale after it (QA A1, round 2).
        generation += 1
        pendingLock = nil
        // A check under way would act on what it knew before the sleep; the watchdog starts it afresh.
        stopVerifying()
        perform(machine.handle(.interrupted))
        applyMode()
    }

    /// From `NSWorkspace.sessionDidResignActive` / `…DidBecomeActive`.
    func session(active: Bool) {
        tracker.sessionNotice(active: active, at: env.monotonic())
        refreshDesktop()
    }

    /// From the distributed notifications `com.apple.screenIsLocked` / `…Unlocked`.
    func screen(locked: Bool) {
        if locked { tracker.screenLockedNotice(at: env.monotonic()) } else { tracker.screenUnlockedNotice() }
        refreshDesktop()
    }

    /// Reads the desktop afresh and acts on any change.
    func refreshDesktop() {
        let before = desktop
        let now = tracker.read(system.reading(), at: env.monotonic())
        guard now != before else { return }
        generation += 1
        NSLog("Latch: desktop %@", String(describing: now))
        guard machine.isEngaged else { return }
        if !now.isActive {
            stopVerifying()
            perform(machine.handle(.interrupted))
            awake.release()
            notice.hide()
            notice.clearWarning()
            setProtection(.paused(now))
            // On the lock screen or another user's screen, nobody here can read it. When Latch can't
            // tell, the message stays until it can (QA L1, round 2).
            if case .unknown = now { notice.showWarning(Strings.pausedUnknownNotice) }
            applyMode()
        } else {
            // Back on an active desktop (the unlocked notice, session active, Block Again, or a read).
            notice.clearWarning()
            verifyBlocking(failure: .tapLost, announce: false)
        }
    }

    /// The one way back to blocking (QA L4, round 3), at lock time, on every return from a pause, and
    /// after any revival, the watchdog's or the tap's own: switch the tap on if it is off, then read it
    /// back from the system's tap list. A failed or partial read is tried again, `verifyAttempts`
    /// times in all, `verifyRetryInterval` apart; only then does the lock end, for `failure`. Until the
    /// read succeeds the tap blocks if it can, but nothing says "Locked".
    private func verifyBlocking(failure: UnlockReason, announce: Bool) {
        stopVerifying()
        verifying = (0, failure, announce)
        setProtection(.verifying)
        applyMode()
        verifyOnce()
    }

    private func verifyOnce() {
        guard var v = verifying, machine.isEngaged, desktop.isActive else { return }
        v.attempt += 1
        verifying = v
        revivalsChecked = input.revivals
        if !input.isWorking, input.revive() { NSLog("Latch: the tap was off and is back on") }
        let report = input.inspect()
        if input.isWorking, let report, report.enabled, report.coverage.isFull {
            verifying = nil
            if !awake.hold() { NSLog("Latch: couldn't hold every keep-awake assertion; retrying every 30 s") }
            setProtection(.on)
            applyMode()
            // Secure input may have come on meanwhile, or ended: decide that before saying anything,
            // and take down a warning about typing that has stopped (QA round 4).
            checkSecureInput()
            if protection == .on { notice.clearWarning() }
            if v.announce { showIfBlocking(Strings.lockedNotice) }
            return
        }
        guard v.attempt >= LockTiming.verifyAttempts else {
            NSLog("Latch: the tap isn't reported whole yet (%@); trying again", String(describing: report))
            cancelVerify = scheduler.once(LockTiming.verifyRetryInterval) { [weak self] in
                self?.cancelVerify = nil
                self?.verifyOnce()
            }
            return
        }
        verifying = nil
        NSLog("Latch: the tap isn't reported whole after %d tries (%@); letting go", v.attempt, String(describing: report))
        if v.failure == .notCovered { lastCoverage = report?.coverage ?? Coverage(keyboard: false, mouse: false) }
        perform(machine.handle(.mustRelease(v.failure)))
    }

    private func stopVerifying() {
        cancelVerify?(); cancelVerify = nil
        verifying = nil
    }

    /// Once a second while engaged.
    func watchdogTick() {
        guard machine.isEngaged else { return }
        if !system.hasAccessibility {
            perform(machine.handle(.mustRelease(.accessLost)))
            return
        }
        // A return from a pause starts its own check here.
        refreshDesktop()
        guard machine.isEngaged, desktop.isActive, verifying == nil else { return }
        // The tap is off, or switched itself back on since the last check, or a check was cut short
        // by a sleep: read it back again.
        if !input.isWorking || input.revivals != revivalsChecked || protection == .verifying {
            NSLog("Latch: the tap was switched off or back on; checking it again")
            verifyBlocking(failure: .tapLost, announce: false)
            return
        }
        checkSecureInput()
    }

    /// Keystrokes into a secure field bypass every tap (TN2150), so Esc can't reach Latch either. The
    /// only holder that is fine is Latch's own prompt, showing now: the latest lookup found exactly its
    /// one window, and the holder is that window's process (QA L4, rounds 3 and 4). For any other holder,
    /// another app's dialog drawn by the same system process included, say so on screen and let a
    /// click ask for the prompt.
    ///
    /// While the prompt is up this is decided at each lookup (five a second). A holder that doesn't
    /// match gets one more lookup, in case the window was changing, then the warning. (On macOS 27.2
    /// the window is found within a tenth of a second and secure input comes on seconds later, so an
    /// ordinary prompt never waits.)
    private func checkSecureInput(atLookup: Bool = false) {
        guard protection == .on || protection.clickUnlocks else { return }
        var leaking = false
        var owner: String?
        if case .on(let holder, let isPrompt, let pid) = system.secureInput() {
            let current = routing.current(atUptime: env.uptime())
            let ours = machine.isPrompting && isPrompt && pid != nil && pid == current.pid
            leaking = !ours
            owner = holder
        }
        if machine.isPrompting {
            if !leaking {
                unmatchedLookups = 0
            } else {
                if atLookup { unmatchedLookups += 1 }
                guard unmatchedLookups >= 2 else { return }
            }
        }
        if leaking {
            guard protection != .typingLeaks(owner: owner) else {
                // The same holder as before the prompt, whose warning the prompt hid: it comes back at
                // the second unmatched lookup (QA round 5), once.
                if machine.isPrompting, atLookup, unmatchedLookups == 2 { notice.showWarning(leakWarning(owner)) }
                return
            }
            NSLog("Latch: secure input is on while locked (%@): its keystrokes bypass the lock", owner ?? "unknown app")
            setProtection(.typingLeaks(owner: owner))
            notice.showWarning(leakWarning(owner))
            applyMode()
        } else if case .typingLeaks = protection {
            notice.clearWarning()
            setProtection(.on)
            applyMode()
        }
    }

    /// A few times a second while the prompt is up.
    func routingTick() {
        guard machine.isPrompting, desktop.isActive else { return }
        routing = locator.routing(validUntil: env.uptime() + PromptRouting.lifetime)
        // Follow the prompt: when it appears or moves, put the pointer on it if it isn't already.
        if let window = routing.window, window != promptWindow {
            promptWindow = window
            if let p = locator.pointerLocation(), window.contains(p) {} else { locator.movePointer(into: window) }
        }
        applyMode()
        checkSecureInput(atLookup: true)
    }

    func promptTimedOut(attempt: Int) { perform(machine.handle(.promptTimedOut(attempt: attempt))) }

    private func authFinished(attempt: Int, _ outcome: AuthOutcome) {
        guard case .authenticating(let n) = machine.phase, n == attempt else { return }
        // A success counts only for a prompt still within its time, on the desktop it was asked on.
        // Read the desktop now, not at the next poll.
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
            checkSecureInput()
            reshowWarning()
        case .promptEnded(let outcome):
            endPrompt()
            applyMode()
            // Without the prompt, any secure-input holder is a leak: decide before saying "Locked".
            checkSecureInput()
            switch outcome {
            case .cancelled, .success: showIfBlocking(Strings.lockedNotice)
            case .failed: showIfBlocking(Strings.stillLockedNotice)
            case .unavailable:
                // Stays locked and says so, but only if blocking is confirmed now (QA L4, round 3); the
                // power button is the way out if the prompt never comes back.
                showIfBlocking(Strings.promptUnavailableNotice)
            }
            reshowWarning()
        case .release(let reason):
            release(reason)
        }
        onPhaseChange?(machine.phase)
    }

    private func engage() {
        guard input.start() else {
            // No tap, so nothing was ever blocked: "Latch didn't lock", not "stopped locking".
            lastCoverage = Coverage(keyboard: false, mouse: false)
            perform(machine.handle(.mustRelease(.notCovered)))
            return
        }
        generation += 1
        pendingLock = nil
        cancelWatchdog = scheduler.repeating(LockTiming.watchdogInterval) { [weak self] in self?.watchdogTick() }
        cancelActivity = scheduler.repeating(LockTiming.userActivityInterval) { [weak self] in
            guard let self, self.desktop.isActive else { return }
            self.awake.nudge()
        }
        // Read the tap back from the system before saying anything, by the same path as every return;
        // if it never reads back whole, "Latch didn't lock".
        verifyBlocking(failure: .notCovered, announce: true)
    }

    private func showPrompt(_ attempt: Int) {
        routing = .none
        unmatchedLookups = 0
        promptWindow = nil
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
        cancelRouting?(); cancelRouting = nil
        cancelPromptTimeout?(); cancelPromptTimeout = nil
        routing = .none
        unmatchedLookups = 0
        promptWindow = nil
    }

    private func release(_ reason: UnlockReason) {
        stopVerifying()
        endPrompt()
        auth.cancel()
        cancelWatchdog?(); cancelWatchdog = nil
        cancelActivity?(); cancelActivity = nil
        generation += 1
        pendingLock = nil
        input.apply(.passAll, .none, generation: generation, clickUnlocks: false)
        input.stop()
        awake.release()
        notice.hide()
        notice.clearWarning()
        setProtection(.off)
        onReleased?(reason)
    }

    /// The secure-input warning. While a prompt is up a click can't open another, so the warning doesn't
    /// say "click to unlock" then (QA, 0.1.0); it does again once the prompt has closed.
    private func leakWarning(_ owner: String?) -> String {
        machine.isPrompting ? Strings.typingLeaksLine(owner) : Strings.typingLeaksNotice(owner)
    }

    /// The prompt hid the warning; if it still applies, it comes back.
    private func reshowWarning() {
        switch protection {
        case .typingLeaks(let owner): notice.showWarning(Strings.typingLeaksNotice(owner))
        case .paused(.unknown): notice.showWarning(Strings.pausedUnknownNotice)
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
