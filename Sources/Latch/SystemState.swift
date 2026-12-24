import AppKit
import ApplicationServices
import Carbon
import LatchCore

/// Reads what the system is doing: Accessibility access, secure keyboard entry, the lock screen.
@MainActor
final class SystemState: SystemStateReading {
    var hasAccessibility: Bool { AXIsProcessTrusted() }

    /// Secure input hides keystrokes from every event tap (TN2150), so a lock taken while it is on
    /// would let typing through to the app that holds it.
    func secureInput() -> SecureInputState {
        guard IsSecureEventInputEnabled() else { return .off }
        guard let pid = Self.secureInputOwnerPID() else { return .on(owner: nil) }
        let name = NSRunningApplication(processIdentifier: pid)?.localizedName
            ?? SystemPromptLocator.path(of: pid).map { ($0 as NSString).lastPathComponent }
        return .on(owner: name)
    }

    /// Not a documented key. When it is missing the value is nil, and only the notifications count.
    var screenIsLocked: Bool? {
        guard let session = Self.session() else { return nil }
        // The key appears while locked; with the dictionary there and the key absent, it is unlocked.
        return (session["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false
    }

    /// `kCGSessionOnConsoleKey` is documented (CGSession.h). Assumed true if unreadable, so a
    /// missing value blocks rather than leaks.
    var sessionOnConsole: Bool {
        (Self.session()?[kCGSessionOnConsoleKey] as? NSNumber)?.boolValue ?? true
    }

    /// The process holding secure input, from the session dictionary. Not a documented key:
    /// nil if this macOS doesn't provide it.
    nonisolated static func secureInputOwnerPID() -> pid_t? {
        guard IsSecureEventInputEnabled() else { return nil }
        return (session()?["kCGSSessionSecureInputPID"] as? NSNumber)?.int32Value
    }

    nonisolated private static func session() -> [String: Any]? {
        CGSessionCopyCurrentDictionary() as? [String: Any]
    }
}
