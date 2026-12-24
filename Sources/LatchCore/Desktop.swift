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
/// evidence that this desktop is back: an "unlocked" or "session active" notification, or the person
/// choosing Block Again from Latch's menu. `loginwindow` leaving the front counts too, but only when it
/// was the only sign seen (QA L1, round 4). Without that, after a short grace the state is `unknown`:
/// Latch doesn't block, and says so on screen.
public struct DesktopTracker: Equatable, Sendable {
    public private(set) var state: DesktopState = .active
    /// When the current lock-screen or user-switch spell started; nil when there is none.
    public private(set) var spellSince: TimeInterval?
    /// `loginwindow` was seen in front during this spell.
    public private(set) var loginWindowSeen = false
    /// A sign other than `loginwindow` was seen during this spell: the lock-screen key, a "locked"
    /// notice, or another session. Then only a notification or Block Again ends it.
    public private(set) var otherSignSeen = false
    /// When the latest sign of a lock screen or a session change came: a "locked" notice, a session
    /// notice, the key, `loginwindow` in front, another session, or an unreadable session. Every new
    /// one restarts the grace, inside a spell too (QA, 0.1.0).
    public private(set) var lastSignAt: TimeInterval?
    private var resignedAt: TimeInterval?

    /// How long a fresh sign of the lock screen counts as "locked" before it becomes "can't tell", and
    /// how long after any sign a lock request can't stand for the desktop.
    public static let grace: TimeInterval = 5

    public init() {}

    public var inSpell: Bool { spellSince != nil }

    public mutating func screenLockedNotice(at now: TimeInterval) {
        startSpell(now)
        otherSignSeen = true
        lastSignAt = now
    }

    public mutating func screenUnlockedNotice() { endSpell() }

    /// A lock asked for from the menu or the shortcut, while not locked, ends a lingering spell only if
    /// both hold (QA, 0.1.0): no sign in the last `grace` seconds, and `r`, read just now, is clearly this
    /// desktop (this session on the console, no lock key, a known front app that isn't `loginwindow`).
    /// Anything unreadable or unknown leaves the spell, and the request is refused as before.
    public mutating func confirmByRequest(_ r: DesktopReading, at now: TimeInterval) -> Bool {
        guard inSpell, let last = lastSignAt, now - last > Self.grace,
              r.onConsole == true, !r.screenLockKey, r.loginWindowFront == false else { return false }
        confirmDesktop()
        return true
    }

    public mutating func sessionNotice(active: Bool, at now: TimeInterval) {
        lastSignAt = now
        if active {
            // Becoming active again follows the login window's own check.
            resignedAt = nil
            endSpell()
        } else {
            resignedAt = now
            startSpell(now)
            otherSignSeen = true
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
        // Every sign is recorded before anything else can return, so none is lost when another reading
        // is unreadable (QA L1, rounds 3 and 4).
        if r.screenLockKey { startSpell(now); otherSignSeen = true; lastSignAt = now }
        if r.loginWindowFront == true { startSpell(now); loginWindowSeen = true; lastSignAt = now }
        guard let onConsole = r.onConsole else {
            lastSignAt = now
            return .unknown("macOS didn't say whether this session has the screen")
        }
        if !onConsole { startSpell(now); otherSignSeen = true; lastSignAt = now; return .away }
        if let at = resignedAt, now - at < Self.grace { return .away }
        if r.screenLockKey || r.loginWindowFront == true { return .screenLocked }
        guard let spell = spellSince else { return .active }
        let since = max(spell, lastSignAt ?? spell)
        // In a spell: only positive evidence ends it. An unknown front app is not evidence, and
        // `loginwindow` leaving is evidence only when it was the only sign.
        if loginWindowSeen, !otherSignSeen, r.loginWindowFront == false {
            endSpell()
            return .active
        }
        return now - since < Self.grace ? .screenLocked : .unknown("Latch can't tell whether your desktop is back")
    }

    private mutating func startSpell(_ now: TimeInterval) {
        if spellSince == nil { spellSince = now; loginWindowSeen = false; otherSignSeen = false }
    }

    private mutating func endSpell() {
        spellSince = nil
        loginWindowSeen = false
        otherSignSeen = false
    }
}
