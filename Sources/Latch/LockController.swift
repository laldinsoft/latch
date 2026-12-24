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
    func apply(_ mode: TapMode, _ routing: PromptRouting)
    /// The main thread is alive. If this stops for long while locked, the tap stops blocking.
    func heartbeat()
    var onSignal: ((InputDecision.Signal) -> Void)? { get set }
}

@MainActor
protocol Authenticating: AnyObject {
    /// Nil when Touch ID or the password can be asked for; otherwise why not. Shows nothing.
    func problem() -> String?
    /// Shows the system prompt. `completion` runs once, on the main actor.
    func begin(_ completion: @escaping @MainActor (AuthOutcome) -> Void)
    /// Takes the prompt down if it is up; its completion then reports a cancel.
    func cancel()
}

@MainActor
protocol PromptLocating: AnyObject {
    /// A new prompt is about to show: forget what was learned about processes for the last one.
    func promptStarted()
    /// Where the prompt's windows are and whether it has the keyboard, right now.
    func routing() -> PromptRouting
    /// Puts the pointer inside the prompt, so it can be clicked.
    func movePointer(into rect: CGRect)
}

@MainActor
protocol AwakeHolding: AnyObject {
    func hold()
    func release()
    /// Tells macOS the user is active, so the screen saver stays away.
    func nudge()
}

@MainActor
protocol LockNoticing: AnyObject {
    func show(_ text: String)
    func hide()
}

enum SecureInputState: Equatable {
    case off
    case on(owner: String?)
}

@MainActor
protocol SystemStateReading: AnyObject {
    var hasAccessibility: Bool { get }
    func secureInput() -> SecureInputState
    /// The macOS lock screen (or the login window) is up; nil when this macOS doesn't say.
    var screenIsLocked: Bool? { get }
    /// This login session has the screen (not switched out for another user).
    var sessionOnConsole: Bool { get }
}

/// Timers, replaceable in tests. Each returns a function that cancels it.
struct Scheduler {
    var repeating: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> () -> Void
    var once: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> () -> Void

    /// Common run-loop modes, so the watchdog and the prompt's timeout keep running while a menu is
    /// tracked or an alert is modal (a default-mode timer would wait for it to close).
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

/// Locks and unlocks. The phases come from `LockMachine`; this class carries out its actions and
/// feeds it what happens: Esc, the prompt's answer, sleep, user switches, the macOS lock screen,
/// and the watchdog's checks on the tap and on Accessibility access.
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
    private let now: () -> Date
    /// When the "screen is locked" notification last came; for a few seconds after it, the session
    /// dictionary saying "not locked" is taken as lag, not as an unlock.
    private var lockNoticeAt: Date?
    private var reportedSecureInput = false

    /// This login session has the screen (false while another user is switched in).
    private(set) var sessionActive = true
    /// The macOS lock screen is up. It is the stronger lock, and it needs the keyboard.
    private(set) var screenLocked = false
    private(set) var routing = PromptRouting.none
    private var pointerPlaced = false
    private var cancelWatchdog: (() -> Void)?
    private var cancelActivity: (() -> Void)?
    private var cancelRouting: (() -> Void)?
    private var cancelPromptTimeout: (() -> Void)?

    var onPhaseChange: ((LockPhase) -> Void)?
    var onRefused: (([LockBlocker]) -> Void)?
    var onReleased: ((UnlockReason) -> Void)?

    init(input: InputBlocking, auth: Authenticating, locator: PromptLocating, awake: AwakeHolding,
         notice: LockNoticing, system: SystemStateReading, scheduler: Scheduler = .live, now: @escaping () -> Date = Date.init) {
        self.input = input; self.auth = auth; self.locator = locator; self.awake = awake
        self.notice = notice; self.system = system; self.scheduler = scheduler; self.now = now
        self.input.onSignal = { [weak self] signal in self?.received(signal) }
    }

    var phase: LockPhase { machine.phase }
    var isEngaged: Bool { machine.isEngaged }

    /// The mode the tap is in now: the machine's, unless the screen belongs to macOS or to someone else.
    var effectiveTapMode: TapMode { sessionActive && !screenLocked ? machine.tapMode : .passAll }

    // MARK: Requests

    /// The checks that must pass before locking: without any of them there would be a way
    /// round the lock, or no way out of it.
    func preflight() -> [LockBlocker] {
        var blockers: [LockBlocker] = []
        if !system.hasAccessibility { blockers.append(.noAccessibility) }
        if let why = auth.problem() { blockers.append(.cannotAuthenticate(why)) }
        if case .on(let owner) = system.secureInput() { blockers.append(.secureInput(owner: owner)) }
        return blockers
    }

    func lock() { perform(machine.handle(.lockRequested(blockers: preflight()))) }
    func unlockChosen() { perform(machine.handle(.unlockChosen)) }
    /// Latch is exiting: let go of everything now.
    func quit() { perform(machine.handle(.mustRelease(.quitting))) }
    func debugDeadline() { perform(machine.handle(.mustRelease(.debugDeadline))) }

    private func received(_ signal: InputDecision.Signal) {
        switch signal {
        case .escape:
            perform(machine.handle(.escapePressed))
        case .touched:
            if machine.phase == .locked, effectiveTapMode == .blockAll { notice.show(Strings.lockedNotice) }
        }
    }

    // MARK: What the system tells us

    func systemWillSleep() { perform(machine.handle(.interrupted)) }

    func session(active: Bool) {
        sessionActive = active
        if !active { perform(machine.handle(.interrupted)) }
        applyMode()
    }

    /// From the distributed notifications `com.apple.screenIsLocked` / `…Unlocked`.
    func screen(locked: Bool) {
        lockNoticeAt = locked ? now() : nil
        setScreenLocked(locked)
    }

    private func setScreenLocked(_ locked: Bool) {
        guard locked != screenLocked else { return }
        screenLocked = locked
        if locked { perform(machine.handle(.interrupted)) }
        applyMode()
    }

    /// The session dictionary, read when locking and every second while locked. It catches a missed
    /// notification either way, but doesn't overrule a fresh "locked" notification.
    private func readScreenState() {
        guard let locked = system.screenIsLocked else { return }
        if !locked, let at = lockNoticeAt, now().timeIntervalSince(at) < Self.lockNoticeGrace { return }
        setScreenLocked(locked)
    }

    static let lockNoticeGrace: TimeInterval = 5

    /// Once a second while engaged.
    func watchdogTick() {
        guard machine.isEngaged else { return }
        input.heartbeat()
        if !system.hasAccessibility {
            perform(machine.handle(.mustRelease(.accessLost)))
            return
        }
        if !input.isWorking, !input.revive() {
            perform(machine.handle(.mustRelease(.tapLost)))
            return
        }
        let onConsole = system.sessionOnConsole
        if onConsole != sessionActive { session(active: onConsole) }
        readScreenState()
        // Keystrokes into a secure field bypass every tap (TN2150). Latch can't stop that once locked;
        // it records it.
        if case .on(let owner) = system.secureInput(), !machine.isPrompting {
            if !reportedSecureInput { NSLog("Latch: secure input turned on while locked (%@): its keystrokes bypass the lock", owner ?? "unknown app") }
            reportedSecureInput = true
        } else {
            reportedSecureInput = false
        }
    }

    /// A few times a second while the prompt is up.
    func routingTick() {
        guard machine.isPrompting else { return }
        routing = locator.routing()
        if !pointerPlaced, let first = routing.windows.first {
            locator.movePointer(into: first)
            pointerPlaced = true
        }
        applyMode()
    }

    func promptTimedOut(attempt: Int) { perform(machine.handle(.promptTimedOut(attempt: attempt))) }

    private func authFinished(attempt: Int, _ outcome: AuthOutcome) {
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
        case .promptEnded(let outcome):
            endPrompt()
            applyMode()
            switch outcome {
            case .cancelled, .success: notice.show(Strings.lockedNotice)
            case .failed: notice.show(Strings.stillLockedNotice)
            case .unavailable: notice.show(Strings.promptUnavailableNotice)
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
        awake.hold()
        // A missed notification must not leave a new lock passing everything.
        sessionActive = system.sessionOnConsole
        readScreenState()
        reportedSecureInput = false
        applyMode()
        cancelWatchdog = scheduler.repeating(LockTiming.watchdogInterval) { [weak self] in self?.watchdogTick() }
        cancelActivity = scheduler.repeating(LockTiming.userActivityInterval) { [weak self] in self?.awake.nudge() }
        notice.show(Strings.lockedNotice)
    }

    private func showPrompt(_ attempt: Int) {
        routing = .none
        pointerPlaced = false
        locator.promptStarted()
        notice.hide()
        // Prompt mode with no prompt found yet: nothing passes until its windows are seen.
        applyMode()
        cancelRouting = scheduler.repeating(LockTiming.routingInterval) { [weak self] in self?.routingTick() }
        cancelPromptTimeout = scheduler.once(LockTiming.promptTimeout) { [weak self] in self?.promptTimedOut(attempt: attempt) }
        auth.begin { [weak self] outcome in self?.authFinished(attempt: attempt, outcome) }
    }

    private func endPrompt() {
        cancelRouting?(); cancelRouting = nil
        cancelPromptTimeout?(); cancelPromptTimeout = nil
        routing = .none
    }

    private func release(_ reason: UnlockReason) {
        endPrompt()
        auth.cancel()
        cancelWatchdog?(); cancelWatchdog = nil
        cancelActivity?(); cancelActivity = nil
        input.apply(.passAll, .none)
        input.stop()
        awake.release()
        notice.hide()
        onReleased?(reason)
    }

    private func applyMode() {
        input.apply(effectiveTapMode, machine.isPrompting ? routing : .none)
    }
}
