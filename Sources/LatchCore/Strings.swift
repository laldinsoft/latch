import Foundation

/// Every string a person can see, in one place.
public enum Strings {
    public static let appName = "Latch"

    // MARK: Menu, unlocked
    public static func lockItem(_ shortcut: Shortcut) -> String { "Lock Keyboard and Trackpad  \(shortcut.symbols)" }
    public static let lockItemNoShortcut = "Lock Keyboard and Trackpad"
    /// The ways macOS may offer, in the order it tries them; Latch doesn't choose.
    public static let authMethods = "Touch ID, Apple Watch or your password"
    public static let unlockHint = "To unlock: Esc, then \(authMethods)"
    /// Shown whenever installing or registering the shortcut fails, which isn't always another app's doing.
    public static func shortcutTaken(_ shortcut: Shortcut) -> String { "\(shortcut.spoken) isn't available · lock from this menu" }
    public static let accessItem = "Allow Accessibility Access…"
    public static let accessNeeded = "Latch needs Accessibility access to lock"
    public static let launchAtLogin = "Launch at Login"
    public static let launchAtLoginApproval = "Launch at Login — Approval Needed…"
    public static let updatesMenu = "Updates"
    public static let checkForUpdates = "Check for Updates…"
    public static let checkAutomatically = "Check Automatically"
    public static let installAutomatically = "Install Automatically"
    public static func installAndRelaunch(_ version: String) -> String { "Install \(version) and Relaunch" }
    public static let about = "About Latch"
    public static let quit = "Quit Latch"
    public static let debugSuffix = " (debug build)"
    /// The menu bar glyph, for VoiceOver. The locked glyph shows only while blocking is confirmed.
    public static let glyphOpen = "Latch, unlocked"
    public static let glyphLocked = "Latch, locked"
    public static func tooltip(_ shortcut: Shortcut) -> String { "Latch · \(shortcut.spoken) to lock, Esc to unlock" }
    /// When the shortcut couldn't be registered (QA S1): point at the menu instead.
    public static let tooltipNoShortcut = "Latch · lock from this menu, Esc to unlock"

    // MARK: Menu, locked (only software can open it while locked, for example over Screen Sharing)
    /// A remote Esc is software input and passes, so the menu points at Unlock… too.
    public static let lockedLine = "Locked · Esc on this Mac, or Unlock… below"
    /// While the block is being switched on and read back, and whenever it isn't confirmed.
    public static let verifyingLine = "Checking that keys and clicks are blocked…"
    public static let pausedLockScreenLine = "Not blocking while the macOS lock screen is up"
    public static let pausedAwayLine = "Not blocking while another user has the screen"
    public static let pausedUnknownLine = "Not blocking: Latch can't tell whether your desktop is back · choose Block Again"
    public static func typingLeaksLine(_ owner: String?) -> String {
        "Typing isn't blocked: \(owner ?? "another app") has secure input on"
    }
    public static let unlockItem = "Unlock…"
    /// Shown while Latch can't tell whether the desktop is back: choosing it says it is.
    public static let blockAgainItem = "Block Again"

    // MARK: On screen while locked
    public static let lockedNotice = "Locked · press Esc"
    public static let stillLockedNotice = "Still locked · press Esc to try again"
    /// The prompt couldn't be shown, or ended with an error.
    public static let promptUnavailableNotice = "The unlock prompt failed · still locked · press Esc to try again"
    /// Shown for as long as another app's secure input hides typing from Latch.
    public static func typingLeaksNotice(_ owner: String?) -> String {
        "Typing isn't blocked: \(owner ?? "another app") has secure input on · click to unlock"
    }
    /// Shown for as long as Latch can't tell whether the desktop is back (QA L1, round 2).
    public static let pausedUnknownNotice = "Latch isn't blocking: it can't tell whether your desktop is back · choose Block Again from its menu"
    /// Latch's main thread didn't answer for a while, and the tap let input through for part of it.
    public static func stalledNotice(seconds: Int) -> String {
        "Latch stopped responding for about \(seconds) s · keys and clicks may have got through"
    }

    // MARK: The system prompt ("“Latch” is trying to …")
    public static let promptReason = "unlock the keyboard and trackpad"

    // MARK: Refusals
    public static let refusedTitle = "Latch didn't lock"
    public static let refusedNoAccess =
        "Latch needs Accessibility access to block the keyboard and trackpad. Turn Latch on in System Settings ▸ Privacy & Security ▸ Accessibility, then lock again."
    /// `why` is LocalAuthentication's own sentence; it ends the message, with a full stop.
    public static func refusedNoAuth(_ why: String) -> String {
        let said = why.trimmingCharacters(in: .whitespacesAndNewlines)
        let ended = said.hasSuffix(".") || said.hasSuffix("!") || said.hasSuffix("?") ? said : said + "."
        return "macOS can't ask for \(authMethods) on this Mac, so there would be no way to unlock. macOS says: \(ended)"
    }
    public static func refusedDesktop(_ why: String) -> String {
        "Latch locks only your own desktop, and it can't confirm that yours is the one on screen: \(why). Try again in a moment."
    }
    /// A lock-screen spell that never ended (a missed "unlocked" notice): what clears it. New for 0.1.0,
    /// round 3; for the writer to check.
    public static let refusedDesktopUnknown =
        "Latch locks only your own desktop, and it can't tell whether yours is back on screen. To clear this, lock the Mac with macOS (Control–Command–Q), unlock it, and lock Latch again."
    public static func refusedSecureInput(_ owner: String?) -> String {
        let who = owner.map { "\($0) has" } ?? "Another app has"
        return "\(who) secure input on (a focused password field, or a setting such as Terminal's Secure Keyboard Entry). macOS hides those keystrokes from Latch, so they would get through. Click out of the password field or turn the setting off, then lock again."
    }
    public static let openAccessibility = "Open Accessibility Settings"
    public static let ok = "OK"

    // MARK: When a lock ends without an unlock
    public static let accessLostTitle = "Latch stopped locking"
    public static let accessLost =
        "Latch's Accessibility access was turned off while Latch was locked, so it let go of the keyboard and trackpad and quit. To use Latch again, turn it on in System Settings ▸ Privacy & Security ▸ Accessibility."
    public static let tapLostTitle = "Latch stopped locking"
    public static let tapLost = "Latch couldn't keep the keyboard and trackpad blocked, so it let go of them. They work as usual now."
    public static let notCoveredTitle = "Latch didn't lock"
    public static func notCovered(_ coverage: Coverage) -> String {
        let what = !coverage.keyboard && !coverage.mouse ? "the keyboard or the trackpad" : (!coverage.keyboard ? "the keyboard" : "the trackpad and mouse")
        return "macOS didn't confirm that Latch's block covers \(what), so Latch let go at once."
    }

    // MARK: About
    public static func aboutCredits(_ shortcut: Shortcut?) -> String {
        let lock = shortcut.map { "\($0.spoken) locks" } ?? "Lock Keyboard and Trackpad, in the menu bar menu, locks"
        return "\(lock) the keyboard and trackpad. Esc, then \(authMethods), unlocks. It doesn't replace the macOS lock screen.\nhttps://github.com/laldinsoft/latch"
    }

    // MARK: Updates
    public static let updateBusy = "An update check or install is already running."
    public static let tryAgain = "Try again in a moment."
    public static let upToDateTitle = "Latch is up to date."
    public static func upToDate(_ version: String?) -> String { "You have \(version ?? "this version"), and there is no newer release." }
    public static let checkFailedTitle = "Couldn't check for updates."
    public static let installFailedTitle = "The update wasn't installed."
    public static func updateAvailableTitle(_ version: String) -> String { "Latch \(version) is available." }
    public static func updateAvailable(_ current: String?) -> String {
        "You have \(current ?? "an older version"). Installing replaces this copy and reopens Latch."
    }
    public static let installAndRelaunchButton = "Install and Relaunch"
    public static let notNow = "Not Now"
    public static let releaseNotes = "Release Notes"
    public static func installedTitle(_ version: String) -> String { "Latch \(version) is installed." }
    public static let installedReopen =
        "It couldn't reopen by itself. Choose Quit Latch from its menu, then open Latch again to use the new version."
    /// `checked` is " · checked <date>", or empty before the first check.
    public static func statusIdle(_ version: String, auto: Bool, checked: String) -> String {
        (auto ? "Version \(version)" : "Automatic checks are off") + checked
    }
    public static let statusChecking = "Checking…"
    public static func statusUpToDate(_ version: String, checked: String) -> String { "Up to date (\(version))\(checked)" }
    public static func statusAvailable(_ version: String, checked: String) -> String { "Version \(version) is available\(checked)" }
    public static func checkedSuffix(_ date: String) -> String { " · checked \(date)" }
    public static func statusDownloading(_ version: String) -> String { "Downloading \(version)…" }
    public static func statusReady(_ version: String, auto: Bool) -> String {
        auto ? "Version \(version) is ready and installs once Latch has been unlocked for a minute" : "Version \(version) is ready to install"
    }
    /// After a failed check: a waiting copy goes in only on a click until a check succeeds.
    public static func statusReadyUnconfirmed(_ version: String) -> String {
        "Version \(version) is ready · waits for the next successful check, or install it now"
    }
    public static func statusInstalled(_ version: String) -> String { "Version \(version) is installed · quit and reopen Latch to use it" }
    /// The copy an update replaced, when the Trash refused it.
    public static func statusWithLeftover(_ status: String, _ path: String) -> String {
        "\(status) · the previous version didn't go to the Trash and may still be at \(path)"
    }
    public static func statusFailed(_ why: String) -> String { "Failed: \(why)" }
}
