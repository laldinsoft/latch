import Foundation

/// Whether this login session's desktop is in front of the person at the Mac. Latch blocks only on
/// positive evidence that it is (QA L1): unknown is never treated as "active", and the macOS lock
/// screen and other users' sessions are never blocked.
public enum DesktopState: Equatable, Sendable {
    case active
    /// The macOS lock screen (or this session's login window) is up.
    case screenLocked
    /// Another user has the screen (fast user switching), or this session isn't on the console.
    case away
    /// The evidence is missing or contradicts itself.
    case unknown(String)

    public var isActive: Bool { self == .active }
}

/// The last `com.apple.screenIsLocked` / `com.apple.screenIsUnlocked` notification, with its time on
/// the monotonic clock (seconds; a wall-clock change can't make an old notice look recent).
public enum ScreenNotice: Equatable, Sendable {
    case locked(TimeInterval)
    case unlocked(TimeInterval)
}

/// The last `NSWorkspace.sessionDidResignActive` / `…DidBecomeActive` notification, monotonic time.
public struct SessionNotice: Equatable, Sendable {
    public var active: Bool
    public var at: TimeInterval
    public init(active: Bool, at: TimeInterval) { self.active = active; self.at = at }
}

/// Everything Latch can read about the desktop at one moment.
public struct DesktopEvidence: Equatable, Sendable {
    /// `kCGSessionOnConsoleKey` (documented, CGSession.h). Nil: the session dictionary couldn't be read.
    public var onConsole: Bool?
    /// `kCGSessionLoginDoneKey` (documented).
    public var loginDone: Bool?
    /// `CGSSessionScreenIsLocked` (not documented): true when present and set, false when the
    /// dictionary has no such key or it is unset, nil without a dictionary.
    public var screenLockKey: Bool?
    /// The key has been seen set during this run, so this macOS does report it and its absence can be
    /// trusted as "not locked".
    public var screenLockKeySeen: Bool
    public var screenNotice: ScreenNotice?
    public var sessionNotice: SessionNotice?
    /// Monotonic seconds.
    public var now: TimeInterval

    public init(onConsole: Bool?, loginDone: Bool?, screenLockKey: Bool?, screenLockKeySeen: Bool = false,
                screenNotice: ScreenNotice? = nil, sessionNotice: SessionNotice? = nil, now: TimeInterval) {
        self.onConsole = onConsole; self.loginDone = loginDone; self.screenLockKey = screenLockKey
        self.screenLockKeySeen = screenLockKeySeen; self.screenNotice = screenNotice
        self.sessionNotice = sessionNotice; self.now = now
    }
}

public enum Desktop {
    /// How long a notification outweighs a session dictionary that says otherwise (the dictionary may lag).
    public static let lag: TimeInterval = 5

    public static func state(_ e: DesktopEvidence) -> DesktopState {
        guard let onConsole = e.onConsole, let loginDone = e.loginDone, let lockKey = e.screenLockKey else {
            return .unknown("macOS didn't say whether this session has the screen")
        }
        if !onConsole { return .away }
        if !loginDone { return .screenLocked }
        if let s = e.sessionNotice, !s.active, e.now - s.at < lag {
            // A switch away the dictionary doesn't show yet. After the lag the documented key decides.
            return .away
        }
        if lockKey { return .screenLocked }
        if case .locked(let at)? = e.screenNotice {
            if e.now - at < lag { return .screenLocked }
            // The dictionary says unlocked. Trust it only if this macOS has been seen to report the key.
            if !e.screenLockKeySeen { return .unknown("macOS said the screen locked and hasn't said it unlocked") }
        }
        return .active
    }
}
