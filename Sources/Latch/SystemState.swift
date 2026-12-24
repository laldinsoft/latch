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
        return .on(owner: name, isPrompt: path.map(PromptProcess.isAuthenticationUI(executablePath:)) ?? false, pid: pid)
    }

    /// A fresh reading. `kCGSessionOnConsoleKey` is documented (CGSession.h); `CGSSessionScreenIsLocked`
    /// isn't, and only its presence counts. `loginwindow` draws the lock screen; whether it is the
    /// frontmost app then is read from `NSWorkspace` each time.
    func reading() -> DesktopReading {
        let d = CGSessionCopyCurrentDictionary() as? [String: Any]
        let front = NSWorkspace.shared.frontmostApplication
        return DesktopReading(onConsole: d.flatMap { ($0[kCGSessionOnConsoleKey] as? NSNumber)?.boolValue },
                              screenLockKey: (d?["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue == true,
                              // No front app, or one without a bundle id: unknown, not "not loginwindow".
                              loginWindowFront: front?.bundleIdentifier.map { $0 == "com.apple.loginwindow" })
    }

    /// The process holding secure input, from the session dictionary. Not a documented key:
    /// nil if this macOS doesn't provide it.
    nonisolated static func secureInputOwnerPID() -> pid_t? {
        guard IsSecureEventInputEnabled() else { return nil }
        let d = CGSessionCopyCurrentDictionary() as? [String: Any]
        return (d?["kCGSSessionSecureInputPID"] as? NSNumber)?.int32Value
    }
}
