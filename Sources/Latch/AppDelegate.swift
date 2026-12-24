import AppKit
import LatchCore
import LocalAuthentication

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let shortcut = Shortcut.standard
    private let shortcuts = GlobalShortcutManager()
    private let input = InputGuard()
    private lazy var lock = LockController(input: input, auth: LocalAuthPrompt(), locator: SystemPromptLocator(),
                                           awake: PowerAssertion(), notice: LockedNotice(), system: SystemState())
    private let updateSettings = UpdateSettings()
    private lazy var updater = Updater.live(settings: updateSettings, phase: { [unowned self] in lock.phase })
    private var menu: MenuBarController?
    private var signalSources: [DispatchSourceSignal] = []
    private var debugTimer: DispatchSourceTimer?

    static var isDebugBuild: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    /// Set when Latch quits itself after losing Accessibility access; explained at the next launch.
    private static let stoppedKey = "stoppedBecauseAccessWasLost"

    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--probe") { probe(); return }

        // A logout, `kill` or Ctrl-C lets go of the input before exiting. (A crash or SIGKILL takes
        // the tap and the power assertions with the process.)
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.lock.quit() }
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }

        lock.onPhaseChange = { [weak self] phase in
            NSLog("Latch: %@", String(describing: phase))
            self?.refreshMenu()
        }
        lock.onRefused = { [weak self] blockers in self?.explain(blockers) }
        lock.onReleased = { [weak self] reason in self?.released(reason) }

        let menu = MenuBarController(shortcut: shortcut, isDebugBuild: Self.isDebugBuild)
        menu.onLock = { [unowned self] in
            // Let the menu finish closing first.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.lock.lock() }
        }
        menu.onUnlock = { [unowned self] in lock.unlockChosen() }
        menu.onAccess = { InputGuard.requestAccess() }
        menu.onToggleLogin = { [unowned self] in toggleLogin() }
        menu.onCheckForUpdates = { [unowned self] in Task { await updater.check(userInitiated: true) } }
        menu.onToggleAutoCheck = { [unowned self] in updateSettings.autoCheck.toggle(); refreshMenu() }
        menu.onToggleAutoInstall = { [unowned self] in updateSettings.autoInstall.toggle(); refreshMenu() }
        menu.onInstallUpdate = { [unowned self] in Task { await updater.installPending() } }
        menu.onAbout = { [unowned self] in
            NSApp.activate()
            NSApp.orderFrontStandardAboutPanel(options: [.credits: NSAttributedString(string: Strings.aboutCredits(shortcut))])
        }
        menu.onQuit = { NSApp.terminate(nil) }
        menu.onOpenMenu = { [unowned self] in refreshMenu() }
        self.menu = menu

        shortcuts.onPress = { [unowned self] in lock.lock() }
        do {
            try shortcuts.install()
            try shortcuts.register(shortcut)
        } catch {
            menu.shortcutUnavailable()
        }

        observeSystem()
        refreshMenu()
        updater.start()
        explainLastStopIfNeeded()

        #if DEBUG
        lockForDebugIfAsked()
        #endif
    }

    func applicationWillTerminate(_ notification: Notification) {
        lock.quit()
        updater.discardStaged()
    }

    // MARK: The system

    private func observeSystem() {
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.lock.systemWillSleep() }
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.lock.watchdogTick() }
            }
        }
        workspace.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.lock.session(active: false) }
        }
        workspace.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.lock.session(active: true) }
        }
        workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.lock.routingTick() }
        }
        // The macOS lock screen. Not documented names, so the watchdog also reads the session
        // dictionary every second.
        let distributed = DistributedNotificationCenter.default()
        for (name, locked) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
            distributed.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.lock.screen(locked: locked) }
            }
        }
    }

    // MARK: Outcomes

    private func explain(_ blockers: [LockBlocker]) {
        guard let first = blockers.first else { return }
        let alert = NSAlert()
        alert.messageText = Strings.refusedTitle
        switch first {
        case .noAccessibility:
            alert.informativeText = Strings.refusedNoAccess
            alert.addButton(withTitle: Strings.openAccessibility)
            alert.addButton(withTitle: Strings.ok)
        case .cannotAuthenticate(let why):
            alert.informativeText = Strings.refusedNoAuth(why)
        case .secureInput(let owner):
            alert.informativeText = Strings.refusedSecureInput(owner)
        }
        NSLog("Latch: lock refused: %@", String(describing: blockers))
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn, first == .noAccessibility { InputGuard.requestAccess() }
    }

    private func released(_ reason: UnlockReason) {
        NSLog("Latch: released (%@)", String(describing: reason))
        switch reason {
        case .accessLost:
            // A tap left behind after access is withdrawn has been reported to keep blocking clicks;
            // the process exiting removes it for certain. The next launch explains.
            UserDefaults.standard.set(true, forKey: Self.stoppedKey)
            DispatchQueue.main.async { NSApp.terminate(nil) }
        case .tapLost:
            let alert = NSAlert()
            alert.messageText = Strings.tapLostTitle
            alert.informativeText = Strings.tapLost
            NSApp.activate()
            alert.runModal()
        case .authenticated, .quitting, .debugDeadline:
            break
        }
    }

    private func explainLastStopIfNeeded() {
        guard UserDefaults.standard.bool(forKey: Self.stoppedKey) else { return }
        UserDefaults.standard.removeObject(forKey: Self.stoppedKey)
        let alert = NSAlert()
        alert.messageText = Strings.accessLostTitle
        alert.informativeText = Strings.accessLost
        NSApp.activate()
        alert.runModal()
    }

    // MARK: Menu

    private func refreshMenu() {
        let installable = (updater.staged?.version ?? updater.pending?.version)?.description
        menu?.update(phase: lock.phase, hasAccess: InputGuard.hasAccess, loginEnabled: LoginItemManager.isEnabled,
                     loginNeedsApproval: LoginItemManager.needsApproval, updateStatus: updater.statusText,
                     autoCheck: updateSettings.autoCheck, autoInstall: updateSettings.autoInstall,
                     installable: installable, updaterBusy: updater.busy)
    }

    private func toggleLogin() {
        if LoginItemManager.needsApproval { LoginItemManager.openSettings(); return }
        do { try LoginItemManager.setEnabled(!LoginItemManager.isEnabled) } catch { LoginItemManager.openSettings() }
        refreshMenu()
    }

    // MARK: Checks without locking

    /// `--probe`: report what Latch would need, change nothing, show nothing, and quit. It never
    /// installs a tap or shows a prompt (`canEvaluatePolicy` only asks).
    private func probe() {
        let context = LAContext()
        var error: NSError?
        let can = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
        let biometry: String
        switch context.biometryType {
        case .touchID: biometry = "Touch ID"
        case .none: biometry = "none"
        default: biometry = "other (\(context.biometryType.rawValue))"
        }
        let system = SystemState()
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let blockers = lock.preflight()
        let lines = [
            "Latch \(version)\(Self.isDebugBuild ? " (debug build)" : "")",
            "accessibility: \(InputGuard.hasAccess ? "granted" : "not granted")",
            "unlock prompt: \(can ? "available" : "unavailable: \(error?.localizedDescription ?? "?")"), biometry: \(biometry)",
            "secure input: \(system.secureInput())",
            "screen locked: \(system.screenIsLocked.map { "\($0)" } ?? "unknown"), session on console: \(system.sessionOnConsole)",
            "screens: \(NSScreen.screens.count)",
            "would lock: \(blockers.isEmpty ? "yes" : "no: \(blockers)")"
        ]
        // Printed for Terminal, and logged for `open`, which has no terminal.
        for line in lines {
            print(line)
            NSLog("Latch probe: %@", line)
        }
        NSApp.terminate(nil)
    }

    #if DEBUG
    /// `--lock-for <seconds>` (debug builds only): lock at launch; after that many seconds, let go
    /// of the input and quit, whatever state Latch is in. Four layers, so no single stuck part
    /// can keep the Mac locked:
    /// 1. the tap's own callback passes every event once the deadline is reached;
    /// 2. a timer on its own queue switches the tap off;
    /// 3. the main thread then records the release and quits;
    /// 4. if the main thread hasn't quit five seconds later, the process exits from that queue.
    private func lockForDebugIfAsked() {
        let seconds: Double
        switch DebugLockArgument.parse(CommandLine.arguments) {
        case .absent: return
        case .invalid(let why):
            FileHandle.standardError.write(Data("Latch: \(why)\n".utf8))
            exit(2)
        case .seconds(let s): seconds = s
        }
        let input = self.input
        input.openAt(monotonicNanoseconds: clock_gettime_nsec_np(CLOCK_MONOTONIC) + UInt64(seconds * 1_000_000_000))
        let queue = DispatchQueue(label: "Latch debug deadline")
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(wallDeadline: .now() + seconds, leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            input.forceOpen()
            FileHandle.standardError.write(Data("Latch: --lock-for time is up; input released, quitting.\n".utf8))
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.lock.debugDeadline() }
                exit(0)
            }
            queue.asyncAfter(deadline: .now() + 5) { _exit(0) }
        }
        timer.resume()
        debugTimer = timer
        FileHandle.standardError.write(Data("""
            Latch (debug): locking for \(Int(seconds)) s. Press Esc, then Touch ID or your password, to unlock earlier.
            After \(Int(seconds)) s Latch lets go of the input and quits, whatever state it is in.

            """.utf8))
        lock.lock()
        if !lock.isEngaged {
            FileHandle.standardError.write(Data("Latch (debug): did not lock: \(lock.preflight())\n".utf8))
        }
    }
    #endif
}
