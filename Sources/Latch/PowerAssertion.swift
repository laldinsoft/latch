import Foundation
import IOKit.pwr_mgt

/// Keeps the Mac awake while locked, and only then: no idle display sleep (which, per Apple, also
/// stops idle system sleep), no idle system sleep, and a "user is active" declaration every 30
/// seconds so the screen saver doesn't start. A sleeping display or a screen saver would wake on a
/// touch that Latch drops. macOS releases all of these if Latch exits or crashes.
@MainActor
final class PowerAssertion: AwakeHolding {
    private var display: IOPMAssertionID = 0
    private var system: IOPMAssertionID = 0
    private var activity: IOPMAssertionID = 0
    private var held = false

    func hold() {
        guard !held else { return }
        held = true
        _ = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                        IOPMAssertionLevel(kIOPMAssertionLevelOn), "Latch is locked" as CFString, &display)
        _ = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                        IOPMAssertionLevel(kIOPMAssertionLevelOn), "Latch is locked" as CFString, &system)
        nudge()
    }

    func nudge() {
        guard held else { return }
        // Reuses `activity` after the first call, as the API intends.
        _ = IOPMAssertionDeclareUserActivity("Latch is locked" as CFString, kIOPMUserActiveLocal, &activity)
    }

    func release() {
        guard held else { return }
        held = false
        for id in [display, system, activity] where id != 0 { IOPMAssertionRelease(id) }
        display = 0; system = 0; activity = 0
    }
}
