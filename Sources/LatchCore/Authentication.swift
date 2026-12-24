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

    /// A window of that process that could be the prompt: a dialog on one display, not a full-screen
    /// layer. It is measured against the display holding its centre (QA L2: a small second display
    /// must not disqualify a dialog on the main one). Off every display, or half a display or more: no.
    /// `screens` are in the same top-left-origin global coordinates as `rect`.
    public static func isPlausibleWindow(_ rect: CGRect, screens: [CGRect]) -> Bool {
        guard rect.width >= 40, rect.height >= 40 else { return false }
        let centre = CGPoint(x: rect.midX, y: rect.midY)
        guard let screen = screens.first(where: { $0.contains(centre) }) else { return false }
        return rect.width * rect.height < 0.5 * screen.width * screen.height
    }
}

/// One on-screen window, as the window list describes it.
public struct WindowInfo: Equatable, Sendable {
    public var number: Int
    public var pid: Int32
    public var bounds: CGRect
    public var alpha: Double
    /// Its process is the system's authentication interface (`PromptProcess`).
    public var isPromptProcess: Bool
    /// It was already on screen before this prompt was asked for, so it isn't this prompt.
    public var existedBefore: Bool

    public init(number: Int, pid: Int32, bounds: CGRect, alpha: Double = 1, isPromptProcess: Bool, existedBefore: Bool = false) {
        self.number = number; self.pid = pid; self.bounds = bounds; self.alpha = alpha
        self.isPromptProcess = isPromptProcess; self.existedBefore = existedBefore
    }
}

/// Which window, if any, is the prompt (QA L3). Exactly one plausible window of the prompt's process,
/// new since the prompt was asked for, counts. Clicks go to it only if no other process's window is in
/// front of it where they overlap, and the tap checks the window under the pointer again at each click.
public enum PromptPick: Equatable, Sendable {
    case none
    /// More than one plausible prompt window: nothing passes.
    case ambiguous(count: Int)
    /// The prompt, and whether a window of another process is in front of part of it (then clicks don't pass).
    case found(WindowInfo, occludedBy: WindowInfo?)

    /// `windows` front to back, as the window list returns them.
    public static func choose(_ windows: [WindowInfo], screens: [CGRect]) -> PromptPick {
        let candidates = windows.indices.filter {
            let w = windows[$0]
            return w.isPromptProcess && !w.existedBefore && w.alpha > 0 && PromptProcess.isPlausibleWindow(w.bounds, screens: screens)
        }
        guard let index = candidates.first else { return .none }
        guard candidates.count == 1 else { return .ambiguous(count: candidates.count) }
        let prompt = windows[index]
        // Any other window in front counts, the same process's included (QA L3, round 3).
        let blocker = windows[..<index].first {
            $0.number != prompt.number && $0.alpha > 0 && $0.bounds.intersects(prompt.bounds)
        }
        return .found(prompt, occludedBy: blocker)
    }

    /// The routing this pick allows: a click route only if nothing else is in front of the prompt.
    public func routing(validUntil: UInt64) -> PromptRouting {
        guard case .found(let prompt, nil) = self else { return PromptRouting(validUntil: validUntil) }
        return PromptRouting(window: prompt.bounds, pid: prompt.pid, windowNumber: prompt.number, validUntil: validUntil)
    }

    /// At the moment of a click: is the topmost visible window under `point` the prompt's own window?
    /// `windows` front to back.
    public static func isPromptWindow(at point: CGPoint, in windows: [WindowInfo], promptWindow: Int) -> Bool {
        guard let top = windows.first(where: { $0.alpha > 0 && $0.bounds.contains(point) }) else { return false }
        return top.number == promptWindow
    }
}
