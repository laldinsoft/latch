import Foundation
import IOKit.pwr_mgt

/// Keeps the Mac awake while blocking, and only then: no idle display sleep (which, per Apple, also
/// stops idle system sleep), no idle system sleep, and a "user is active" declaration every 30 seconds
/// to postpone display sleep (Apple doesn't promise this stops the screen saver). A sleeping display
/// or a screen saver would wake on a touch that Latch drops. macOS releases all of these if Latch
/// exits or crashes.
///
/// Every call's result is checked (QA W1): an assertion that failed is retried at the next nudge, and
/// one that failed to release is kept and released again later.
@MainActor
final class PowerAssertion: AwakeHolding {
    private var display: IOPMAssertionID?
    private var system: IOPMAssertionID?
    private var activity: IOPMAssertionID?
    private var wanted = false
    /// Assertions whose release failed, released again at the next chance.
    private var leftover: [IOPMAssertionID] = []

    var isHolding: Bool { wanted && display != nil && system != nil }

    @discardableResult
    func hold() -> Bool {
        wanted = true
        acquireMissing()
        nudge()
        return isHolding
    }

    func nudge() {
        releaseLeftovers()
        guard wanted else { return }
        acquireMissing()
        var id = activity ?? 0
        if IOPMAssertionDeclareUserActivity("Latch is locked" as CFString, kIOPMUserActiveLocal, &id) == kIOReturnSuccess {
            activity = id
        } else {
            NSLog("Latch: declaring user activity failed")
        }
    }

    func release() {
        wanted = false
        for id in [display, system, activity].compactMap({ $0 }) where IOPMAssertionRelease(id) != kIOReturnSuccess {
            NSLog("Latch: releasing a power assertion failed; will retry")
            leftover.append(id)
        }
        display = nil; system = nil; activity = nil
        releaseLeftovers()
    }

    private func acquireMissing() {
        if display == nil { display = create(kIOPMAssertionTypePreventUserIdleDisplaySleep) }
        if system == nil { system = create(kIOPMAssertionTypePreventUserIdleSystemSleep) }
    }

    private func create(_ type: String) -> IOPMAssertionID? {
        var id: IOPMAssertionID = 0
        let status = IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "Latch is locked" as CFString, &id)
        guard status == kIOReturnSuccess else {
            NSLog("Latch: couldn't create the %@ assertion (%d)", type, status)
            return nil
        }
        return id
    }

    private func releaseLeftovers() {
        leftover = leftover.filter { IOPMAssertionRelease($0) != kIOReturnSuccess }
    }
}
