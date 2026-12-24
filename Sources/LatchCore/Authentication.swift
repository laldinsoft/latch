import CoreGraphics
import Foundation

/// LocalAuthentication's error codes (`LAError.Code`), so the mapping can be tested without the
/// framework.
public enum LAErrorCode {
    public static let authenticationFailed = -1
    public static let userCancel = -2
    public static let userFallback = -3
    public static let systemCancel = -4
    public static let passcodeNotSet = -5
    public static let biometryNotAvailable = -6
    public static let biometryNotEnrolled = -7
    public static let biometryLockout = -8
    public static let appCancel = -9
    public static let invalidContext = -10
    public static let notInteractive = -1004
}

extension AuthOutcome {
    /// LocalAuthentication's reply, read the strict way: it is a success only when the reply
    /// says success **and** carries no error. Anything else keeps the Mac locked.
    public static func from(success: Bool, errorCode: Int?) -> AuthOutcome {
        if success, errorCode == nil { return .success }
        switch errorCode {
        case LAErrorCode.userCancel?, LAErrorCode.systemCancel?, LAErrorCode.appCancel?, LAErrorCode.userFallback?:
            return .cancelled
        case LAErrorCode.authenticationFailed?, LAErrorCode.biometryLockout?:
            return .failed
        case let code?:
            return .unavailable(code)
        case nil:
            // "Not successful" with no error: not a success.
            return .unavailable(0)
        }
    }
}

/// Which processes draw the system's authentication prompt. Only their windows get clicks, and
/// only they get the keyboard, while the prompt is up.
public enum PromptProcess {
    /// Executable names of the system's authentication interface. The prompt for
    /// LocalAuthentication is drawn by a system agent, not by Latch; which one has varied
    /// between macOS versions, so the known names are all accepted, and only from `/System`.
    public static let knownNames: Set<String> = [
        "coreautha", "SecurityAgent", "LocalAuthenticationRemoteService", "LocalAuthenticationUIService",
        "LocalAuthenticationUIAgent", "coreauthd"
    ]

    /// True for an executable path that belongs to the system's authentication interface.
    public static func isAuthenticationUI(executablePath path: String) -> Bool {
        guard path.hasPrefix("/System/Library/") || path.hasPrefix("/System/Cryptexes/"),
              !path.contains("/../") else { return false }
        let name = (path as NSString).lastPathComponent
        if knownNames.contains(name) { return true }
        // Anything shipped inside a LocalAuthentication framework (public or private).
        return path.contains("/LocalAuthentication.framework/") || path.contains("/LocalAuthenticationUI.framework/")
            || path.contains("/LocalAuthenticationCore.framework/")
    }

    /// A window of that process that could be the prompt: a dialog, not a full-screen layer. A window
    /// covering half a screen or more is ignored, so clicks can't pass through it to the apps beneath.
    public static func isPlausibleWindow(_ rect: CGRect, screens: [CGRect]) -> Bool {
        guard rect.width >= 40, rect.height >= 40 else { return false }
        let area = rect.width * rect.height
        return !screens.contains { area >= 0.5 * $0.width * $0.height }
    }
}
