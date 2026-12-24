import AppKit
import ApplicationServices
import Carbon
import LatchCore

/// Reads what the system is doing: Accessibility access, secure keyboard entry, the session.
@MainActor
final class SystemState: SystemStateReading {
    var hasAccessibility: Bool { AXIsProcessTrusted() }

    /// Secure input hides keystrokes from every event tap (TN2150), so a lock taken while it is on
    /// would let typing through to the app that holds it. The holder's name can be unknown.
    func secureInput() -> SecureInputState {
        guard IsSecureEventInputEnabled() else { return .off }
        guard let pid = Self.secureInputOwnerPID() else { return .on(owner: nil, isPrompt: false) }
        let path = SystemPromptLocator.path(of: pid)
        let name = NSRunningApplication(processIdentifier: pid)?.localizedName ?? path.map { ($0 as NSString).lastPathComponent }
        return .on(owner: name, isPrompt: path.map(PromptProcess.isAuthenticationUI(executablePath:)) ?? false)
    }

    /// The session dictionary. `kCGSessionOnConsoleKey` and `kCGSessionLoginDoneKey` are documented
    /// (CGSession.h); `CGSSessionScreenIsLocked` isn't. Anything unreadable is nil, never a guess (QA L1).
    func session() -> SessionReading {
        guard let d = CGSessionCopyCurrentDictionary() as? [String: Any] else { return SessionReading() }
        return SessionReading(onConsole: (d[kCGSessionOnConsoleKey] as? NSNumber)?.boolValue,
                              loginDone: (d[kCGSessionLoginDoneKey] as? NSNumber)?.boolValue,
                              screenLockKey: (d["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false)
    }

    /// The process holding secure input, from the session dictionary. Not a documented key:
    /// nil if this macOS doesn't provide it.
    nonisolated static func secureInputOwnerPID() -> pid_t? {
        guard IsSecureEventInputEnabled() else { return nil }
        let d = CGSessionCopyCurrentDictionary() as? [String: Any]
        return (d?["kCGSSessionSecureInputPID"] as? NSNumber)?.int32Value
    }
}

/// Asks macOS for its lock screen through `SACLockScreenImmediate` in the private login framework,
/// the call behind the system's own Lock Screen command. It is private: looked up at run time, and if
/// it is missing Latch says it couldn't hand over and stays locked. Nothing is believed until the
/// session reads as locked.
@MainActor
final class SystemLockScreen: LockScreenLocking {
    private typealias LockNow = @convention(c) () -> Int32

    func lockScreen() -> Bool {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
              let symbol = dlsym(handle, "SACLockScreenImmediate") else {
            NSLog("Latch: SACLockScreenImmediate isn't available on this macOS")
            return false
        }
        let status = unsafeBitCast(symbol, to: LockNow.self)()
        NSLog("Latch: SACLockScreenImmediate returned %d", status)
        return true
    }
}
