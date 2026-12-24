import AppKit
import LatchCore
import LocalAuthentication

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let shortcut = Shortcut.standard
    private let shortcuts = GlobalShortcutManager()
    private let input = InputGuard()
    private let instance = InstanceLock()
    private lazy var lock = LockController(input: input, auth: LocalAuthPrompt(), locator: SystemPromptLocator(),
                                           awake: PowerAssertion(), notice: LockedNotice(), system: SystemState())
    private let updateSettings = UpdateSettings()
    private let updatePrompts = AlertPrompts()
    /// The updater's gate, kept here rather than in the lock code: when a lock was last asked for (a
    /// deferred lock expires 2 s after the click), since when Latch has been unlocked, and how many
    /// locks have been asked for or started.
    private var lockAskedAt: TimeInterval?
    private var unlockedSince = AppDelegate.now()
    private var lockCount = 0
    private lazy var updater = Updater.live(
        settings: updateSettings, prompts: updatePrompts,
        // Not while one of Latch's own alerts runs modally either: a quit from inside one may wait for it.
        canAct: { [unowned self] in
            NSApp.modalWindow == nil && UpdateTiming.mayAct(phase: lock.phase, lockAskedAt: lockAskedAt, now: Self.now())
        },
        isQuiet: { [unowned self] in
            NSApp.modalWindow == nil
                && UpdateTiming.isQuiet(phase: lock.phase, lockAskedAt: lockAskedAt, unlockedSince: unlockedSince, now: Self.now())
        },
        lockCount: { [unowned self] in lockCount })
    private var menu: MenuBarController?
    private var signalSources: [DispatchSourceSignal] = []
    private var shortcutAvailable = true
    private var debugTimer: DispatchSourceTimer?
    private var hardExitTimer: DispatchSourceTimer?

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

        // Debug builds: arm --lock-for before anything else can run, alerts included, its hard exit
        // first and on its own (QA D1).
        #if DEBUG
        let debugLock = armDebugDeadlineIfAsked()
        #endif

        // One Latch at a time: a second copy quits before it does anything.
        switch instance.acquire() {
        case .acquired: break
        case .heldElsewhere:
            NSLog("Latch: another copy of Latch is already running; this one quits")
            exit(0)
        case .failed(let error):
            // Can't tell; run rather than never run, and say so.
            NSLog("Latch: couldn't take the single-copy lock (errno %d); checking the running apps", error)
        }
        // The lock file can be replaced or unreadable, so the running apps are checked too.
        if InstanceLock.olderCopyRunning() {
            NSLog("Latch: another copy of Latch is already running; this one quits")
            exit(0)
        }

        // A logout, `kill` or Ctrl-C lets go of the input, from a background queue so a busy main
        // thread can't hold it up. (A crash or SIGKILL takes the tap and the power assertions with
        // the process.)
        let input = self.input
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global(qos: .userInitiated))
            source.setEventHandler {
                input.forceOpen()
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }

        lock.onPhaseChange = { [weak self] phase in
            NSLog("Latch: %@", String(describing: phase))
            self?.lockPhaseChanged(phase)
            // Carbon never sees the shortcut's key-up while locked (QA S1).
            self?.shortcuts.resetPressState()
            self?.refreshMenu()
        }
        lock.onProtectionChange = { [weak self] protection in
            NSLog("Latch: protection %@", String(describing: protection))
            self?.refreshMenu()
        }
        lock.onRefused = { [weak self] blockers in self?.explain(blockers) }
        lock.onReleased = { [weak self] reason in self?.released(reason) }

        let menu = MenuBarController(shortcut: shortcut, isDebugBuild: Self.isDebugBuild)
        // A lock asked for while the menu is still closing waits for it (and expires 2 s after the click).
        menu.onLock = { [unowned self] in askToLock() }
        menu.onUnlock = { [unowned self] in lock.unlockChosen() }
        menu.onAccess = { InputGuard.requestAccess() }
        menu.onToggleLogin = { [unowned self] in toggleLogin() }
        menu.onCheckForUpdates = { [unowned self] in Task { await updater.check(userInitiated: true) } }
        menu.onToggleAutoCheck = { [unowned self] in updateSettings.autoCheck.toggle(); refreshMenu() }
        menu.onToggleAutoInstall = { [unowned self] in updateSettings.autoInstall.toggle(); refreshMenu() }
        menu.onInstallUpdate = { [unowned self] shown in
            let click = lockCount  // at the click, not when the task runs
            Task { await updater.installPending(shown: shown, click: click) }
        }
        menu.onAbout = { [unowned self] in
            NSApp.activate()
            let credits = Strings.aboutCredits(shortcutAvailable ? shortcut : nil)
            NSApp.orderFrontStandardAboutPanel(options: [.credits: NSAttributedString(string: credits)])
        }
        menu.onQuit = { NSApp.terminate(nil) }
        menu.onOpenMenu = { [unowned self] in refreshMenu() }
        self.menu = menu

        shortcuts.onPress = { [unowned self] in askToLock() }
        do {
            try shortcuts.install()
            try shortcuts.register(shortcut)
        } catch {
            shortcutAvailable = false
            menu.shortcutUnavailable()
        }

        observeSystem()
        refreshMenu()
        updatePrompts.lockCount = { [unowned self] in lockCount }
        updater.start()
        // After launch, not during it; anything queued after this runs once the alert is closed.
        DispatchQueue.main.async { [weak self] in self?.explainLastStopIfNeeded() }

        #if DEBUG
        if debugLock {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.lock.lock()
                if !self.lock.isEngaged { NSLog("Latch (debug): did not lock: %@", String(describing: self.lock.preflight())) }
            }
        }
        #endif
    }

    /// A lock from the menu or the shortcut. The update windows close and the updater sees the
    /// request before the lock itself starts.
    private func askToLock() {
        // One reading, so the gate's two seconds and the deferred lock's end together.
        let now = Self.now()
        lockAskedAt = now
        lockCount += 1
        updatePrompts.dismissAll()
        lock.lock(requestedAt: now)
    }

    private func lockPhaseChanged(_ phase: LockPhase) {
        if phase == .unlocked {
            unlockedSince = Self.now()
        } else {
            lockCount += 1
            updatePrompts.dismissAll()
        }
    }

    /// The monotonic clock the controller uses, in seconds.
    private static func now() -> TimeInterval { TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000 }

    func applicationWillTerminate(_ notification: Notification) {
        lock.quit()
        updater.discardStaged()
        instance.release()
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
        // The macOS lock screen. Not documented names, so the session dictionary is read too. Delivered
        // immediately: by default a distributed notification waits while the app is inactive, which
        // an accessory app nearly always is (review round 2).
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(self, selector: #selector(screenDidLock), name: Notification.Name("com.apple.screenIsLocked"),
                                object: nil, suspensionBehavior: .deliverImmediately)
        distributed.addObserver(self, selector: #selector(screenDidUnlock), name: Notification.Name("com.apple.screenIsUnlocked"),
                                object: nil, suspensionBehavior: .deliverImmediately)
    }

    @objc private func screenDidLock(_ note: Notification) { lock.screen(locked: true) }
    @objc private func screenDidUnlock(_ note: Notification) { lock.screen(locked: false) }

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
        case .desktopNotConfirmed(let why):
            alert.informativeText = Strings.refusedDesktop(why)
        case .desktopUnknown:
            alert.informativeText = Strings.refusedDesktopUnknown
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
            inform(Strings.tapLostTitle, Strings.tapLost)
        case .notCovered:
            inform(Strings.notCoveredTitle, Strings.notCovered(lock.lastCoverage))
        case .authenticated, .quitting, .debugDeadline:
            break
        }
    }

    /// An alert, shown after the current work rather than inside it.
    private func inform(_ title: String, _ text: String) {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = text
            NSApp.activate()
            alert.runModal()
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
        let installable = updater.installed == nil ? updater.staged?.version ?? updater.pending?.version : nil
        menu?.update(phase: lock.phase, protection: lock.protection, hasAccess: InputGuard.hasAccess,
                     loginEnabled: LoginItemManager.isEnabled, loginNeedsApproval: LoginItemManager.needsApproval,
                     updateStatus: updater.statusText, autoCheck: updateSettings.autoCheck,
                     autoInstall: updateSettings.autoInstall, installable: installable, updaterBusy: updater.busy)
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
            "session: \(system.reading()) → desktop \(lock.desktop)",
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
    /// of the input and quit, whatever state Latch is in. Armed first thing at launch, before any
    /// alert or lock control. Three independent layers, each reading the monotonic clock (counting
    /// sleep, immune to clock changes):
    /// 1. the hard exit, armed first on its own queue, does nothing but `_exit` five seconds after
    ///    the deadline: no shutdown work can hold it up (QA D1, round 2);
    /// 2. the tap's own callback passes every event once the deadline is reached;
    /// 3. at the deadline a second timer switches the tap off and asks the main thread to quit.
    /// Returns true if a lock was asked for.
    private func armDebugDeadlineIfAsked() -> Bool {
        let seconds: Double
        switch DebugLockArgument.parse(CommandLine.arguments) {
        case .absent: return false
        case .invalid(let why):
            FileHandle.standardError.write(Data("Latch: \(why)\n".utf8))
            exit(2)
        case .seconds(let s): seconds = s
        }
        let deadline = clock_gettime_nsec_np(CLOCK_MONOTONIC) + UInt64(seconds * 1_000_000_000)
        let hardExit = deadline + 5_000_000_000
        let exitTimer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "Latch hard exit"))
        exitTimer.schedule(deadline: .now() + 0.25, repeating: 0.25, leeway: .milliseconds(20))
        exitTimer.setEventHandler { if clock_gettime_nsec_np(CLOCK_MONOTONIC) >= hardExit { _exit(0) } }
        exitTimer.resume()
        hardExitTimer = exitTimer

        let input = self.input
        input.openAt(monotonicNanoseconds: deadline)
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "Latch debug deadline"))
        var released = false
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25, leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in
            guard clock_gettime_nsec_np(CLOCK_MONOTONIC) >= deadline, !released else { return }
            released = true
            input.forceOpen()
            MainRunLoop.perform {
                NSLog("Latch: --lock-for time is up; input released, quitting")
                self?.lock.debugDeadline()
                exit(0)
            }
        }
        timer.resume()
        debugTimer = timer
        FileHandle.standardError.write(Data("""
            Latch (debug): locking for \(Int(seconds)) s. Press Esc, then use \(Strings.authMethods), to unlock earlier.
            After \(Int(seconds)) s Latch lets go of the input and quits, whatever state it is in.

            """.utf8))
        return true
    }
    #endif
}
