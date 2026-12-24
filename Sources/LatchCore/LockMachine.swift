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
    /// Touch ID or the login password, confirmed by LocalAuthentication.
    case authenticated
    /// Accessibility access was withdrawn while locked: Latch can no longer drop input.
    case accessLost
    /// The event tap stopped and could not be started again.
    case tapLost
    /// Latch is quitting (logout, restart, `kill`, Quit).
    case quitting
    /// Debug builds only: the `--lock-for` time ran out.
    case debugDeadline
    /// Prompts kept failing to show or be usable, so Latch locked the Mac with macOS's own lock screen
    /// and let go once that was confirmed up (QA L2). The person unlocks macOS, not Latch.
    case handedToLockScreen
    /// Latch's check that its tap really drops keys and the mouse failed when locking (QA L4).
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
    /// Latch can't confirm that this session's desktop is the one on screen (QA L1).
    case desktopNotConfirmed(String)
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
    /// `wasUsable`: the prompt was found on screen at some point (a window or the keyboard).
    case promptTimedOut(attempt: Int, wasUsable: Bool)
    /// Sleep, a user switch or the macOS lock screen: the prompt goes, the lock stays.
    case interrupted
    /// The macOS lock screen is confirmed up after a hand-over.
    case lockScreenConfirmed
    /// Asking macOS to lock the screen failed, or it wasn't confirmed in time.
    case handOverFailed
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
    /// Prompts keep failing: take any prompt down and ask macOS to lock the screen. Stay locked until
    /// `.lockScreenConfirmed`.
    case handOver
    /// The hand-over didn't happen; stay locked, and prompts may be tried again.
    case handOverFailed
    /// Remove the tap, let the Mac sleep again.
    case release(UnlockReason)
}

public struct LockMachine: Equatable, Sendable {
    public private(set) var phase: LockPhase = .unlocked
    /// Numbers the prompts, so an answer to an earlier one is recognised and ignored.
    public private(set) var attempts = 0
    /// Prompts in a row that couldn't be shown or used (an error, or a timeout with the prompt never
    /// found on screen). A cancel or a wrong password shows the prompt works, and resets it.
    public private(set) var unusablePrompts = 0
    /// Waiting for the macOS lock screen after a hand-over.
    public private(set) var handingOver = false

    /// After this many unusable prompts in a row, hand over to the macOS lock screen.
    public static let unusablePromptLimit = 3

    public init() {}

    public var isEngaged: Bool { phase != .unlocked }
    public var isPrompting: Bool { if case .authenticating = phase { return true } else { return false } }

    public mutating func handle(_ event: LockEvent) -> LockAction {
        switch (phase, event) {
        case (.unlocked, .lockRequested(let blockers)):
            guard blockers.isEmpty else { return .refuse(blockers) }
            phase = .locked
            unusablePrompts = 0
            handingOver = false
            return .engage

        case (.locked, .escapePressed), (.locked, .unlockChosen):
            // No new prompt while macOS is being asked to lock the screen.
            guard !handingOver else { return .none }
            attempts += 1
            phase = .authenticating(attempt: attempts)
            return .showPrompt(attempt: attempts)

        // Esc while the prompt is up cancels it. The menu can't start a second one.
        case (.authenticating(let n), .escapePressed):
            phase = .locked
            return .dismissPrompt(attempt: n)

        case (.authenticating(let n), .authFinished(let attempt, let outcome)) where attempt == n:
            phase = .locked
            switch outcome {
            case .success:
                phase = .unlocked
                return .release(.authenticated)
            case .cancelled, .failed:
                unusablePrompts = 0
                return .promptEnded(outcome)
            case .unavailable:
                return countUnusable() ?? .promptEnded(outcome)
            }

        case (.authenticating(let n), .promptTimedOut(let attempt, let usable)) where attempt == n:
            phase = .locked
            if usable { unusablePrompts = 0; return .dismissPrompt(attempt: n) }
            return countUnusable() ?? .dismissPrompt(attempt: n)

        case (.authenticating(let n), .interrupted):
            phase = .locked
            return .dismissPrompt(attempt: n)

        case (.locked, .lockScreenConfirmed) where handingOver:
            handingOver = false
            phase = .unlocked
            return .release(.handedToLockScreen)

        case (.locked, .handOverFailed) where handingOver:
            handingOver = false
            unusablePrompts = 0
            return .handOverFailed

        case (.locked, .mustRelease(let reason)), (.authenticating, .mustRelease(let reason)):
            // Only a prompt's own success may say "authenticated", and only a confirmed lock screen
            // may say "handed over".
            guard reason != .authenticated, reason != .handedToLockScreen else { return .none }
            phase = .unlocked
            handingOver = false
            return .release(reason)

        default:
            // Includes every answer to a prompt that is no longer showing, success or not.
            return .none
        }
    }

    /// Counts one unusable prompt; at the limit, starts the hand-over.
    private mutating func countUnusable() -> LockAction? {
        unusablePrompts += 1
        guard unusablePrompts >= Self.unusablePromptLimit else { return nil }
        unusablePrompts = 0
        handingOver = true
        return .handOver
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
    /// How often the app checks that the tap still works and access is still granted.
    public static let watchdogInterval: TimeInterval = 1
    /// How often the prompt's windows and keyboard focus are looked up while it is showing.
    public static let routingInterval: TimeInterval = 0.2
    /// How long the "Locked" message stays after the last touch.
    public static let noticeDuration: TimeInterval = 1.6
    /// How often the Mac is told the user is active while locked, so the screen saver stays away.
    public static let userActivityInterval: TimeInterval = 30
    /// How long Latch waits for its own marked test events to reach its tap (QA L4).
    public static let coverageProbeWait: TimeInterval = 0.3
    /// How often the keyboard check is repeated while blocking.
    public static let coverageInterval: TimeInterval = 5
    /// How long Latch waits for the macOS lock screen after asking for it.
    public static let handOverTimeout: TimeInterval = 10
}

/// What a coverage check found: did Latch's marked test events reach its own tap and get dropped?
public struct Coverage: Equatable, Sendable {
    public var keyboard: Bool
    public var mouse: Bool
    public init(keyboard: Bool, mouse: Bool) { self.keyboard = keyboard; self.mouse = mouse }
    public static let full = Coverage(keyboard: true, mouse: true)
    public var isFull: Bool { keyboard && mouse }
}

/// What Latch can honestly say about the block right now (QA L1, L4). "Locked" only for `.on`.
public enum Protection: Equatable, Sendable {
    /// Unlocked.
    case off
    /// The tap is installed and dropping input, but the check that it covers keys and the mouse hasn't
    /// come back yet. Nothing says "Locked" yet.
    case checking
    /// Blocking, checked.
    case on
    /// Engaged, but passing everything because this desktop isn't the one on screen, or Latch can't
    /// tell that it is.
    case paused(DesktopState)
    /// Engaged, but typing reaches another app that turned secure input on; clicks still blocked.
    case typingLeaks(owner: String?)
    /// Engaged, but a check while locked didn't see keys or the mouse reach the tap. The lock stays
    /// (a key the tap doesn't see isn't blocked, but ending the lock would let anyone who can cause
    /// a slow check unlock it); Latch says so, lets a click open the prompt, and checks again.
    case unverified
    /// Waiting for the macOS lock screen after prompts kept failing.
    case handingOver

    public var isBlocking: Bool {
        switch self {
        case .on, .checking, .typingLeaks, .unverified, .handingOver: return true
        case .off, .paused: return false
        }
    }

    /// A physical click asks for the prompt, because Esc may not reach Latch.
    public var clickUnlocks: Bool {
        switch self {
        case .typingLeaks, .unverified: return true
        default: return false
        }
    }
}
