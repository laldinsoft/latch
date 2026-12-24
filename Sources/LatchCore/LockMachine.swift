import Foundation

/// The lock's life cycle. The app asks the machine what to do; the machine never touches AppKit.
///
/// The one rule that matters: the only way from `locked` to `unlocked` that counts as an unlock
/// is a successful LocalAuthentication result for the prompt that is showing now. Everything
/// else (cancel, failure, lockout, an error, a timeout, a late answer to a prompt that was
/// already dismissed) leaves the Mac locked. The other ways out are named reasons, never
/// `.authenticated`: the app is quitting, or the lock can no longer be enforced (the event tap or
/// Accessibility access is gone), or a debug build's `--lock-for` ran out.
public enum LockPhase: Equatable, Sendable {
    case unlocked
    /// The physical keyboard, trackpad and mouse are dropped; software input passes.
    case locked
    /// Locked, with the unlock prompt for this attempt on screen.
    case authenticating(attempt: Int)
}

/// Why a lock ended.
public enum UnlockReason: Equatable, Sendable {
    /// macOS confirmed the device owner (Touch ID, Apple Watch or the password).
    case authenticated
    /// Accessibility access was withdrawn while locked: Latch can no longer drop input.
    case accessLost
    /// The event tap stopped, or no longer listens for keys and the mouse, and couldn't be restored.
    case tapLost
    /// Latch is quitting (logout, restart, `kill`, Quit).
    case quitting
    /// Debug builds only: the `--lock-for` time ran out.
    case debugDeadline
    /// When locking, the tap couldn't be started, or didn't report listening for keys and the mouse.
    /// Nothing was ever said to be locked.
    case notCovered
}

/// Why a lock request was refused. Nothing is locked when any of these holds.
public enum LockBlocker: Equatable, Sendable {
    /// No Accessibility access, so no event tap can drop input.
    case noAccessibility
    /// LocalAuthentication can't authenticate this user (for example, no login password).
    /// Locking would leave no way to unlock.
    case cannotAuthenticate(String)
    /// Another app has secure keyboard entry on, so its keystrokes would bypass the lock.
    case secureInput(owner: String?)
    /// Latch can't confirm that this session's desktop is the one on screen.
    case desktopNotConfirmed(String)
    /// A lock-screen spell that never ended: macOS said the screen locked, or another session took it,
    /// and Latch hasn't seen it come back. Locking and unlocking with macOS clears it.
    case desktopUnknown(String)
}

/// How a prompt ended, as LocalAuthentication reported it.
public enum AuthOutcome: Equatable, Sendable {
    case success
    /// Cancelled by the person, by Latch (Esc, timeout, sleep) or by the system.
    case cancelled
    /// Touch ID or the password was wrong too many times for this prompt.
    case failed
    /// The prompt couldn't be shown or ended with an error (code, LocalAuthentication's).
    case unavailable(Int)
}

public enum LockEvent: Equatable, Sendable {
    /// The shortcut or the menu. `blockers` come from the app's checks just before.
    case lockRequested(blockers: [LockBlocker])
    /// Esc on the physical keyboard.
    case escapePressed
    /// "Unlock…" in the menu (only software can reach the menu while locked).
    case unlockChosen
    case authFinished(attempt: Int, AuthOutcome)
    case promptTimedOut(attempt: Int)
    /// Sleep, a user switch or the macOS lock screen: the prompt goes, the lock stays.
    case interrupted
    /// The lock can't continue for this reason; never `.authenticated`.
    case mustRelease(UnlockReason)
}

/// What the app should do after an event.
public enum LockAction: Equatable, Sendable {
    case none
    case refuse([LockBlocker])
    /// Install the tap, keep the Mac awake.
    case engage
    case showPrompt(attempt: Int)
    /// Take down a prompt that is still showing; stay locked.
    case dismissPrompt(attempt: Int)
    /// The prompt ended without unlocking; stay locked.
    case promptEnded(AuthOutcome)
    /// Remove the tap, let the Mac sleep again.
    case release(UnlockReason)
}

public struct LockMachine: Equatable, Sendable {
    public private(set) var phase: LockPhase = .unlocked
    /// Numbers the prompts, so an answer to an earlier one is recognised and ignored.
    public private(set) var attempts = 0

    public init() {}

    public var isEngaged: Bool { phase != .unlocked }
    public var isPrompting: Bool { if case .authenticating = phase { return true } else { return false } }

    public mutating func handle(_ event: LockEvent) -> LockAction {
        switch (phase, event) {
        case (.unlocked, .lockRequested(let blockers)):
            guard blockers.isEmpty else { return .refuse(blockers) }
            phase = .locked
            return .engage

        case (.locked, .escapePressed), (.locked, .unlockChosen):
            attempts += 1
            phase = .authenticating(attempt: attempts)
            return .showPrompt(attempt: attempts)

        // Esc while the prompt is up cancels it. The menu can't start a second one.
        case (.authenticating(let n), .escapePressed):
            phase = .locked
            return .dismissPrompt(attempt: n)

        case (.authenticating(let n), .authFinished(let attempt, let outcome)) where attempt == n:
            if outcome == .success {
                phase = .unlocked
                return .release(.authenticated)
            }
            phase = .locked
            return .promptEnded(outcome)

        case (.authenticating(let n), .promptTimedOut(let attempt)) where attempt == n:
            phase = .locked
            return .dismissPrompt(attempt: n)

        case (.authenticating(let n), .interrupted):
            phase = .locked
            return .dismissPrompt(attempt: n)

        case (.locked, .mustRelease(let reason)), (.authenticating, .mustRelease(let reason)):
            // Only a prompt's own success may say "authenticated".
            guard reason != .authenticated else { return .none }
            phase = .unlocked
            return .release(reason)

        default:
            // Includes every answer to a prompt that is no longer showing, success or not.
            return .none
        }
    }

    /// What the event tap should do with physical input in this phase.
    public var tapMode: TapMode {
        switch phase {
        case .unlocked: return .passAll
        case .locked: return .blockAll
        case .authenticating: return .prompt
        }
    }
}

/// Times the app uses around the lock.
public enum LockTiming {
    /// A prompt left alone this long is taken down; the Mac stays locked.
    public static let promptTimeout: TimeInterval = 60
    /// How often the app checks the tap, access, the desktop and secure input.
    public static let watchdogInterval: TimeInterval = 1
    /// How often the prompt's window is looked up while it is showing.
    public static let routingInterval: TimeInterval = 0.2
    /// How long the "Locked" message stays after the last touch.
    public static let noticeDuration: TimeInterval = 1.6
    /// How often the Mac is told the user is active while locked, so the screen saver stays away.
    public static let userActivityInterval: TimeInterval = 30
    /// A lock asked for inside an alert or an open menu is done only if that closes within this long
    /// of the click or key press.
    public static let deferredLockLimit: TimeInterval = 2
    /// Reading the tap back: this many tries, this far apart, before the lock ends (QA L4, round 3).
    /// A list read can fail once without the tap being gone; four tries take under a second.
    public static let verifyAttempts = 4
    public static let verifyRetryInterval: TimeInterval = 0.25
}

/// Which input an event mask covers. Latch's tap asks for every event type; this reads back what the
/// system reports the tap actually has (`CGGetEventTapList`), at creation and after every revival.
public struct Coverage: Equatable, Sendable {
    public var keyboard: Bool
    public var mouse: Bool
    public init(keyboard: Bool, mouse: Bool) { self.keyboard = keyboard; self.mouse = mouse }
    public static let full = Coverage(keyboard: true, mouse: true)
    public var isFull: Bool { keyboard && mouse }

    /// Key down, key up, modifier changes.
    public static let keyboardTypes: [UInt32] = [10, 11, 12]
    /// Every mouse button down, up and drag, moves, and the scroll wheel.
    public static let mouseTypes: [UInt32] = [1, 2, 3, 4, 5, 6, 7, 22, 25, 26, 27]

    public init(mask: UInt64) {
        func has(_ types: [UInt32]) -> Bool { types.allSatisfy { mask & (UInt64(1) << UInt64($0)) != 0 } }
        self.init(keyboard: has(Self.keyboardTypes), mouse: has(Self.mouseTypes))
    }
}

/// What Latch can honestly say about the block right now. "Locked" only for `.on`.
public enum Protection: Equatable, Sendable {
    /// Unlocked.
    case off
    /// Blocking, and the tap reported enabled with keys and the mouse in its mask.
    case on
    /// Engaged on this desktop, with the tap being switched on and read back (at lock time, on every
    /// return from a pause, after a revival). Nothing says "Locked" until it is confirmed.
    case verifying
    /// Engaged, but passing everything because this desktop isn't the one on screen, or Latch can't
    /// tell that it is.
    case paused(DesktopState)
    /// Engaged, but typing reaches another app that turned secure input on; clicks still blocked.
    case typingLeaks(owner: String?)

    public var isBlocking: Bool {
        switch self {
        case .on, .typingLeaks: return true
        case .off, .paused, .verifying: return false
        }
    }

    /// A physical click asks for the prompt, because Esc can't reach Latch.
    public var clickUnlocks: Bool { if case .typingLeaks = self { return true } else { return false } }
}
