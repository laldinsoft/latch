import AppKit
import Darwin
import LatchCore
import LocalAuthentication

/// The system's own prompt: Touch ID, or the login password when Touch ID isn't available,
/// enrolled or allowed (after a restart, after 48 hours, after five failed fingers). Latch never
/// sees, asks for or stores the password; it only learns success or failure.
@MainActor
final class LocalAuthPrompt: Authenticating {
    private var context: LAContext?

    func problem() -> String? {
        let probe = LAContext()
        var error: NSError?
        // Shows nothing; only asks whether the policy could be evaluated.
        if probe.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) { return nil }
        return error?.localizedDescription ?? "LocalAuthentication can't be used"
    }

    func begin(_ completion: @escaping @MainActor (AuthOutcome) -> Void) {
        cancel()
        // A fresh context every time: an earlier one that succeeded is never asked again.
        let context = LAContext()
        // Never accept a recent unlock of the Mac itself in place of this prompt.
        context.touchIDAuthenticationAllowableReuseDuration = 0
        self.context = context
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: Strings.promptReason) { success, error in
            let code = (error as NSError?)?.code
            let outcome = AuthOutcome.from(success: success, errorCode: code)
            NSLog("Latch: prompt ended: %@ (error %@)", String(describing: outcome), code.map(String.init) ?? "none")
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(outcome) } }
        }
    }

    func cancel() {
        // A pending evaluation then fails with appCancel.
        context?.invalidate()
        context = nil
    }
}

/// Finds the system prompt on screen: its windows (for clicks) and whether it has the keyboard.
@MainActor
final class SystemPromptLocator: PromptLocating {
    private var known: [pid_t: Bool] = [:]
    private var logged: Set<String> = []

    /// Process identities are looked up afresh for each prompt, so a reused process ID or one failed
    /// lookup lasts one prompt at most.
    func promptStarted() { known = [:] }

    func routing() -> PromptRouting {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        // In the same top-left-origin coordinates as the window list: only sizes are compared.
        let screens = NSScreen.screens.map(\.frame)
        var rects: [CGRect] = []
        for w in windows {
            guard let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let boundsDict = w[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1 > 0 else { continue }
            if isAuthenticationUI(pid) {
                let plausible = PromptProcess.isPlausibleWindow(bounds, screens: screens)
                if plausible { rects.append(bounds) }
                note("prompt window: pid \(pid) \(Self.path(of: pid) ?? "?") \(bounds)\(plausible ? "" : " (ignored: too large or too small)")")
            }
        }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let secure = SystemState.secureInputOwnerPID()
        let keyboard = (front.map(isAuthenticationUI) ?? false) || (secure.map(isAuthenticationUI) ?? false)
        note("keyboard: front \(front.map { "\($0) \(Self.path(of: $0) ?? "?")" } ?? "none"), secure input \(secure.map(String.init) ?? "off") → \(keyboard ? "prompt" : "dropped")")
        return PromptRouting(keyboardToPrompt: keyboard, windows: rects)
    }

    func movePointer(into rect: CGRect) {
        CGWarpMouseCursorPosition(CGPoint(x: rect.midX, y: rect.midY))
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    private func isAuthenticationUI(_ pid: pid_t) -> Bool {
        if let cached = known[pid] { return cached }
        let result = Self.path(of: pid).map(PromptProcess.isAuthenticationUI(executablePath:)) ?? false
        known[pid] = result
        return result
    }

    /// Each distinct line once per launch, so the first real run shows which process draws the prompt.
    private func note(_ line: String) {
        guard logged.insert(line).inserted else { return }
        NSLog("Latch: %@", line)
    }

    static func path(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }
}
