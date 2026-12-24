import AppKit
import LatchCore

/// The menu bar item. Unlocked, it offers the lock and the settings. Locked, only software can
/// open it (the physical clicks are dropped), and it offers nothing that unlocks without Touch ID
/// or the password: one line, and "Unlock…", which shows the same prompt as Esc.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let shortcut: Shortcut
    private let title = NSMenuItem(title: Strings.appName, action: nil, keyEquivalent: "")
    private let lockItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let hint = NSMenuItem(title: Strings.unlockHint, action: nil, keyEquivalent: "")
    private let access = NSMenuItem(title: Strings.accessItem, action: nil, keyEquivalent: "")
    private let accessNote = NSMenuItem(title: Strings.accessNeeded, action: nil, keyEquivalent: "")
    private let login = NSMenuItem(title: Strings.launchAtLogin, action: nil, keyEquivalent: "")
    private let updates = NSMenuItem(title: Strings.updatesMenu, action: nil, keyEquivalent: "")
    private let updateStatus = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let checkNow = NSMenuItem(title: Strings.checkForUpdates, action: nil, keyEquivalent: "")
    private let autoCheck = NSMenuItem(title: Strings.checkAutomatically, action: nil, keyEquivalent: "")
    private let autoInstall = NSMenuItem(title: Strings.installAutomatically, action: nil, keyEquivalent: "")
    private let installUpdate = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let about = NSMenuItem(title: Strings.about, action: nil, keyEquivalent: "")
    private let quit = NSMenuItem(title: Strings.quit, action: nil, keyEquivalent: "q")
    private let lockedLine = NSMenuItem(title: Strings.lockedLine, action: nil, keyEquivalent: "")
    private let unlockItem = NSMenuItem(title: Strings.unlockItem, action: nil, keyEquivalent: "")
    private let blockAgainItem = NSMenuItem(title: Strings.blockAgainItem, action: nil, keyEquivalent: "")
    private var separators: [NSMenuItem] = []
    private var shortcutAvailable = true

    var onLock: (() -> Void)?
    var onUnlock: (() -> Void)?
    var onAccess: (() -> Void)?
    var onToggleLogin: (() -> Void)?
    var onCheckForUpdates: (() -> Void)?
    var onToggleAutoCheck: (() -> Void)?
    var onToggleAutoInstall: (() -> Void)?
    /// Passes the version the item showed, so a click never installs a version the user didn't see.
    var onInstallUpdate: ((AppVersion?) -> Void)?
    var onAbout: (() -> Void)?
    var onQuit: (() -> Void)?
    var onOpenMenu: (() -> Void)?

    init(shortcut: Shortcut, isDebugBuild: Bool) {
        self.shortcut = shortcut
        super.init()
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        title.title = Strings.appName + (isDebugBuild ? Strings.debugSuffix : "")
        title.isEnabled = false
        lockItem.title = Strings.lockItem(shortcut)
        hint.isEnabled = false
        accessNote.isEnabled = false
        lockedLine.isEnabled = false
        updateStatus.isEnabled = false

        let sub = NSMenu()
        sub.autoenablesItems = false
        for i in [updateStatus, NSMenuItem.separator(), checkNow, autoCheck, autoInstall] { sub.addItem(i) }
        updates.submenu = sub

        let wiring: [(NSMenuItem, Selector)] = [
            (lockItem, #selector(lockChosen)), (blockAgainItem, #selector(lockChosen)),
            (unlockItem, #selector(unlockChosen)), (access, #selector(accessChosen)),
            (login, #selector(loginChosen)), (checkNow, #selector(checkChosen)), (autoCheck, #selector(autoCheckChosen)),
            (autoInstall, #selector(autoInstallChosen)), (installUpdate, #selector(installChosen)),
            (about, #selector(aboutChosen)), (quit, #selector(quitChosen))
        ]
        for (entry, action) in wiring { entry.target = self; entry.action = action }

        func separator() -> NSMenuItem { let s = NSMenuItem.separator(); separators.append(s); return s }
        for i in [title, separator(), lockItem, hint, access, accessNote, lockedLine, blockAgainItem, unlockItem, separator(),
                  installUpdate, updates, login, about, quit] {
            menu.addItem(i)
        }
        item.menu = menu
        item.button?.setAccessibilityLabel(Strings.appName)
        show(locked: false, protection: .off)
    }

    func menuWillOpen(_ menu: NSMenu) { onOpenMenu?() }

    /// The whole menu for the current phase.
    func update(phase: LockPhase, protection: Protection, hasAccess: Bool, loginEnabled: Bool, loginNeedsApproval: Bool,
                updateStatus status: String, autoCheck check: Bool, autoInstall install: Bool, installable: AppVersion?,
                updaterBusy: Bool) {
        let locked = phase != .unlocked
        show(locked: locked, protection: protection)
        unlockItem.isEnabled = phase == .locked && protection.isBlocking
        guard !locked else { return }
        access.isHidden = hasAccess
        accessNote.isHidden = hasAccess
        lockItem.title = shortcutAvailable ? Strings.lockItem(shortcut) : Strings.lockItemNoShortcut
        login.state = loginEnabled ? .on : (loginNeedsApproval ? .mixed : .off)
        login.title = loginNeedsApproval ? Strings.launchAtLoginApproval : Strings.launchAtLogin
        Self.setLine(updateStatus, status)
        autoCheck.state = check ? .on : .off
        autoInstall.state = install ? .on : .off
        autoInstall.isEnabled = check
        if let installable {
            installUpdate.title = Strings.installAndRelaunch(installable.description)
            installUpdate.representedObject = installable.description
            installUpdate.isHidden = false
            installUpdate.isEnabled = !updaterBusy
        } else {
            installUpdate.representedObject = nil
            installUpdate.isHidden = true
        }
    }

    func shortcutUnavailable() {
        shortcutAvailable = false
        lockItem.title = Strings.lockItemNoShortcut
        Self.setLine(hint, Strings.shortcutTaken(shortcut))
        item.button?.toolTip = Strings.tooltipNoShortcut
    }

    /// The widest a greyed line may be before it wraps: a menu item never wraps by itself, so a long
    /// update failure or a path would run past the edge of a small screen.
    static let lineWidth: CGFloat = 560

    /// Sets a greyed, informational line: as it is if it fits `lineWidth`, otherwise broken into lines
    /// where AppKit would wrap it (between words, or inside a word too long for a line).
    static func setLine(_ item: NSMenuItem, _ text: String) {
        let lines = wrap(text, width: lineWidth)
        if lines.count == 1 {
            item.attributedTitle = nil
            item.title = text
        } else {
            item.title = text
            item.attributedTitle = NSAttributedString(string: lines.joined(separator: "\n"), attributes: [
                .font: NSFont.menuFont(ofSize: 0), .foregroundColor: NSColor.disabledControlTextColor,
            ])
        }
    }

    /// `text` in lines no wider than `width` in the menu font, laid out by AppKit: every character is kept,
    /// in order (QA, 0.1.0: a path loses nothing), so the lines joined again are `text`.
    static func wrap(_ text: String, width: CGFloat) -> [String] {
        let font = NSFont.menuFont(ofSize: 0)
        guard (text as NSString).size(withAttributes: [.font: font]).width > width else { return [text] }
        let storage = NSTextStorage(string: text, attributes: [.font: font])
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        var lines: [String] = []
        var glyph = 0
        let ns = text as NSString
        while glyph < layout.numberOfGlyphs {
            var range = NSRange()
            layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &range)
            lines.append(ns.substring(with: layout.characterRange(forGlyphRange: range, actualGlyphRange: nil)))
            glyph = NSMaxRange(range)
        }
        return lines.isEmpty ? [text] : lines
    }

    /// What the locked menu's first line says: only "Locked" when it is.
    static func statusLine(_ protection: Protection) -> String {
        switch protection {
        case .on: return Strings.lockedLine
        // `.off` shouldn't occur while locked; if it does, it isn't confirmed, so it isn't "Locked".
        case .off, .verifying: return Strings.verifyingLine
        case .paused(.screenLocked): return Strings.pausedLockScreenLine
        case .paused(.away): return Strings.pausedAwayLine
        case .paused: return Strings.pausedUnknownLine
        case .typingLeaks(let owner): return Strings.typingLeaksLine(owner)
        }
    }

    private func show(locked: Bool, protection: Protection) {
        for i in [lockItem, hint, access, accessNote, login, updates, installUpdate, about, quit] { i.isHidden = locked }
        separators.last?.isHidden = locked
        lockedLine.isHidden = !locked
        Self.setLine(lockedLine, Self.statusLine(protection))
        unlockItem.isHidden = !locked
        // While Latch can't tell whether the desktop is back, choosing this says it is.
        if case .paused(.unknown) = protection { blockAgainItem.isHidden = !locked } else { blockAgainItem.isHidden = true }
        // The bolt: shot through the ring only while keys and clicks really are blocked.
        let blocking = locked && protection == .on
        item.button?.image = latchGlyph(locked: blocking)
        item.button?.toolTip = locked ? Self.statusLine(protection) : (shortcutAvailable ? Strings.tooltip(shortcut) : Strings.tooltipNoShortcut)
    }

    @objc private func lockChosen() { onLock?() }
    @objc private func unlockChosen() { onUnlock?() }
    @objc private func accessChosen() { onAccess?() }
    @objc private func loginChosen() { onToggleLogin?() }
    @objc private func checkChosen() { onCheckForUpdates?() }
    @objc private func autoCheckChosen() { onToggleAutoCheck?() }
    @objc private func autoInstallChosen() { onToggleAutoInstall?() }
    @objc private func installChosen(_ sender: NSMenuItem) {
        onInstallUpdate?((sender.representedObject as? String).flatMap(AppVersion.init))
    }
    @objc private func aboutChosen() { onAbout?() }
    @objc private func quitChosen() { onQuit?() }
}
