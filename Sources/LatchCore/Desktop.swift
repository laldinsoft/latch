import Foundation

/// Whether this login session's desktop is the one in front of the person at the Mac. Latch blocks
/// only while it is `active`; the macOS lock screen and other users' sessions are never blocked, and
/// "can't tell" is never treated as active.
public enum DesktopState: Equatable, Sendable {
    case active
    /// The macOS lock screen (or the login window) is, or may still be, up.
    case screenLocked
    /// Another user has the screen, or this session isn't on the console.
    case away
    /// Latch can't tell.
    case unknown(String)

    public var isActive: Bool { self == .active }
}

/// One reading of the system, taken fresh.
public struct DesktopReading: Equatable, Sendable {
    /// `kCGSessionOnConsoleKey` (documented). Nil: the session dictionary couldn't be read.
    public var onConsole: Bool?
    /// `CGSSessionScreenIsLocked` (not documented) is present and set. Its absence proves nothing.
    public var screenLockKey: Bool
    /// The frontmost app is `loginwindow`, which draws the lock screen. Nil: no frontmost app known.
    public var loginWindowFront: Bool?

    public init(onConsole: Bool?, screenLockKey: Bool = false, loginWindowFront: Bool? = false) {
        self.onConsole = onConsole; self.screenLockKey = screenLockKey; self.loginWindowFront = loginWindowFront
    }
}

/// Follows the desktop through lock-screen and user-switch spells (QA L1, round 2).
///
/// A spell starts on any sign of the lock screen or of another session. It ends only on positive
/// evidence that this desktop is back: an "unlocked" or "session active" notification, `loginwindow`
/// leaving the front after it was seen there, or the person confirming from Latch's menu. Without
/// that, after a short grace the state is `unknown`: Latch doesn't block, and says so on screen.
public struct DesktopTracker: Equatable, Sendable {
    public private(set) var state: DesktopState = .active
    /// When the current lock-screen or user-switch spell started; nil when there is none.
    public private(set) var spellSince: TimeInterval?
    /// `loginwindow` was seen in front during this spell, so seeing it leave means the desktop is back.
    public private(set) var loginWindowSeen = false
    private var resignedAt: TimeInterval?

    /// How long a fresh sign of the lock screen counts as "locked" before it becomes "can't tell".
    public static let grace: TimeInterval = 5

    public init() {}

    public var inSpell: Bool { spellSince != nil }

    public mutating func screenLockedNotice(at now: TimeInterval) { startSpell(now) }

    public mutating func screenUnlockedNotice() { endSpell() }

    public mutating func sessionNotice(active: Bool, at now: TimeInterval) {
        if active {
            // Becoming active again follows the login window's own check.
            resignedAt = nil
            endSpell()
        } else {
            resignedAt = now
            startSpell(now)
        }
    }

    /// The person chose to block again from Latch's menu: a click on the menu bar means this desktop
    /// is on screen and usable.
    public mutating func confirmDesktop() {
        resignedAt = nil
        endSpell()
    }

    @discardableResult
    public mutating func read(_ r: DesktopReading, at now: TimeInterval) -> DesktopState {
        state = evaluate(r, now)
        return state
    }

    private mutating func evaluate(_ r: DesktopReading, _ now: TimeInterval) -> DesktopState {
        // `loginwindow` in front is recorded before anything else can return, so it is never lost when
        // another sign is unreadable or also present (QA L1, round 3): seeing it leave later is then
        // the evidence that the desktop is back.
        if r.loginWindowFront == true {
            startSpell(now)
            loginWindowSeen = true
        }
        guard let onConsole = r.onConsole else { return .unknown("macOS didn't say whether this session has the screen") }
        if !onConsole { startSpell(now); return .away }
        if let at = resignedAt, now - at < Self.grace { return .away }
        if r.screenLockKey { startSpell(now); return .screenLocked }
        if r.loginWindowFront == true { return .screenLocked }
        guard let since = spellSince else { return .active }
        // In a spell: only positive evidence ends it. An unknown front app is not evidence.
        if loginWindowSeen, r.loginWindowFront == false {
            endSpell()
            return .active
        }
        return now - since < Self.grace ? .screenLocked : .unknown("Latch can't tell whether your desktop is back")
    }

    private mutating func startSpell(_ now: TimeInterval) {
        if spellSince == nil { spellSince = now; loginWindowSeen = false }
    }

    private mutating func endSpell() {
        spellSince = nil
        loginWindowSeen = false
    }
}
