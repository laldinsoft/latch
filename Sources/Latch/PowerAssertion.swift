import Foundation
import IOKit.pwr_mgt

/// Keeps the Mac awake while blocking, and only then: no idle display sleep (which, per Apple, also
/// stops idle system sleep), no idle system sleep, and a "user is active" declaration every 30 seconds
/// to postpone display sleep (Apple doesn't promise this stops the screen saver). macOS releases all of
/// these if Latch exits or crashes.
///
/// Every call's result is checked. An assertion that failed is retried at the next nudge. One that
/// failed to release is retried on its own schedule, unlocked or not, at 1, 2, 4 … 64 s; if it still
/// fails, that is logged and it is left to macOS to drop when Latch exits.
@MainActor
final class PowerAssertion: AwakeHolding {
    private var display: IOPMAssertionID?
    private var system: IOPMAssertionID?
    private var activity: IOPMAssertionID?
    private var wanted = false
    /// Assertions whose release failed.
    private var leftover: [IOPMAssertionID] = []
    private var retryDelay: TimeInterval = 1
    private var retryScheduled = false

    var isHolding: Bool { wanted && display != nil && system != nil }

    @discardableResult
    func hold() -> Bool {
        wanted = true
        acquireMissing()
        nudge()
        return isHolding
    }

    func nudge() {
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
            leftover.append(id)
        }
        display = nil; system = nil; activity = nil
        if !leftover.isEmpty { scheduleRetry() }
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

    private func scheduleRetry() {
        guard !retryScheduled else { return }
        retryScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.retryScheduled = false
                self.leftover = self.leftover.filter { IOPMAssertionRelease($0) != kIOReturnSuccess }
                guard !self.leftover.isEmpty else { self.retryDelay = 1; return }
                if self.retryDelay >= 64 {
                    NSLog("Latch: %d power assertion(s) wouldn't release; macOS drops them when Latch exits", self.leftover.count)
                    self.retryDelay = 1
                    return
                }
                self.retryDelay *= 2
                self.scheduleRetry()
            }
        }
    }
}
