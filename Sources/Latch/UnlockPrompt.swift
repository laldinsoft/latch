import AppKit
import Darwin
import LatchCore
import LocalAuthentication

/// The system's own prompt for the device owner: Touch ID, a paired Apple Watch, or the login password,
/// whichever macOS offers (Touch ID isn't offered after a restart, after 48 hours, or after five failed
/// fingers). Latch never sees, asks for or stores the password; it only learns success or failure, and
/// not which way the person proved it.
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
            // By the main run loop, so the answer is served inside an alert or menu too (QA L5).
            MainRunLoop.perform { completion(outcome) }
        }
    }

    func cancel() {
        // A pending evaluation then fails with appCancel.
        context?.invalidate()
        context = nil
    }
}

/// Finds the system prompt on screen: its one window (for clicks) and whether it has the keyboard.
/// On a Mac with macOS 27.2 the prompt is `coreautha`, one window, 260 × 257 and then 260 × 317
/// with the password field.
@MainActor
final class SystemPromptLocator: PromptLocating {
    /// Processes known to be the prompt. Only matches are remembered; a process that didn't match, or
    /// whose path couldn't be read, is looked up again every time (QA L2).
    private var prompts: Set<pid_t> = []
    private var windowsBefore: Set<Int> = []
    private var logged: Set<String> = []

    func promptStarted() {
        prompts = []
        windowsBefore = Set(Self.windowList().compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.intValue })
    }

    func routing(validUntil: UInt64) -> PromptRouting {
        let screens = Self.screensInWindowCoordinates()
        var infos: [WindowInfo] = []
        for w in Self.windowList() {
            guard let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let number = (w[kCGWindowNumber as String] as? NSNumber)?.intValue,
                  let boundsDict = w[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else { continue }
            let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            let isPrompt = isAuthenticationUI(pid)
            infos.append(WindowInfo(number: number, pid: pid, bounds: bounds, alpha: alpha, isPromptProcess: isPrompt))
            if isPrompt {
                note("prompt window: pid \(pid) \(Self.path(of: pid) ?? "?") \(bounds)")
            } else if !windowsBefore.contains(number), alpha > 0 {
                // A window that appeared during the prompt from a process Latch doesn't know: logged
                // once, so a prompt drawn by another process shows up in the logs.
                note("other window during the prompt: pid \(pid) \(Self.path(of: pid) ?? "?") \(bounds)")
            }
        }
        let pick = PromptPick.choose(infos, screens: screens)
        switch pick {
        case .ambiguous(let count): note("prompt ambiguous: \(count) candidate windows; nothing passes")
        case .found(_, let blocker?): note("prompt covered by pid \(blocker.pid) \(Self.path(of: blocker.pid) ?? "?") \(blocker.bounds); no clicks pass")
        default: break
        }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let secure = SystemState.secureInputOwnerPID()
        let routing = pick.routing(frontmostPID: front, secureInputPID: secure, validUntil: validUntil)
        note("keyboard: front \(front.map { "\($0) \(Self.path(of: $0) ?? "?")" } ?? "none"), secure input \(secure.map(String.init) ?? "off") → \(routing.keyboardToPrompt ? "prompt" : "dropped")")
        return routing
    }

    func pointerLocation() -> CGPoint? { CGEvent(source: nil)?.location }

    func movePointer(into rect: CGRect) {
        CGWarpMouseCursorPosition(CGPoint(x: rect.midX, y: rect.midY))
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    private func isAuthenticationUI(_ pid: pid_t) -> Bool {
        if prompts.contains(pid) { return true }
        guard let path = Self.path(of: pid), PromptProcess.isAuthenticationUI(executablePath: path) else { return false }
        prompts.insert(pid)
        return true
    }

    /// On-screen windows, front to back.
    private static func windowList() -> [[String: Any]] {
        CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    }

    /// Display frames in the window list's coordinates: origin at the top left of the main display, y down.
    private static func screensInWindowCoordinates() -> [CGRect] {
        guard let main = NSScreen.screens.first else { return [] }
        return NSScreen.screens.map { s in
            CGRect(x: s.frame.minX, y: main.frame.maxY - s.frame.maxY, width: s.frame.width, height: s.frame.height)
        }
    }

    /// Each distinct line once per launch.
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
