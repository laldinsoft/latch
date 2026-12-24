import AppKit
import Foundation
import LatchCore

/// What the updater needs from the outside, so its order of operations can be tested
/// with stand-ins.
@MainActor
protocol UpdateBackend: AnyObject {
    func fetchRelease() async throws -> ReleaseInfo
    /// Download, verify and stage; the installed app is untouched.
    func prepare(_ release: ReleaseInfo, current: AppVersion?) async throws -> UpdateInstaller.Staged
    /// Check the staged app again. Slow (signature and Gatekeeper), so it runs before
    /// the final go-ahead.
    func reverify(_ staged: UpdateInstaller.Staged) async throws
    /// Only the exchange. Quick and synchronous: called straight after the final go-ahead.
    func swap(_ staged: UpdateInstaller.Staged) throws
    func discard(_ staged: UpdateInstaller.Staged, committed: Bool)
    func checkReplaceable() throws
    func relaunch()
}

/// Asks before anything visible happens; replaced in tests.
@MainActor
protocol UpdatePrompts: AnyObject {
    func inform(_ title: String, _ text: String)
    /// True to install now.
    func offer(_ release: ReleaseInfo, current: AppVersion?) -> Bool
}

/// The two update switches, kept in UserDefaults. Both on by default, as in Trading Clock.
@MainActor
final class UpdateSettings {
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: ["autoCheckUpdates": true, "autoInstallUpdates": true])
    }
    var autoCheck: Bool {
        get { defaults.bool(forKey: "autoCheckUpdates") }
        set { defaults.set(newValue, forKey: "autoCheckUpdates") }
    }
    var autoInstall: Bool {
        get { defaults.bool(forKey: "autoInstallUpdates") }
        set { defaults.set(newValue, forKey: "autoInstallUpdates") }
    }
}

/// Checks GitHub Releases for a newer Latch at launch and about once a day, and with
/// "Check for Updates…". Adapted from Trading Clock's updater; the market-hours gate is replaced
/// by Latch's own: **nothing is swapped or relaunched while the Mac is locked or the unlock prompt
/// is up**, automatic or manual. A relaunched copy starts unlocked, so a relaunch while locked
/// would be an unlock without authentication.
///
/// One operation at a time: a check or an install holds `busy`, and the other waits its turn (it
/// is refused, not queued). An install prepares in the background, then asks again, on the main
/// actor and with nothing awaited in between, whether it may swap and relaunch. If not, the
/// verified update stays staged and goes in at the next minute that allows it.
@MainActor
final class Updater {
    enum State: Equatable {
        case idle, checking, upToDate, available(AppVersion), downloading(AppVersion), ready(AppVersion), failed(String)
    }

    private(set) var state: State = .idle
    private(set) var lastChecked: Date? { didSet { defaults.set(lastChecked, forKey: "lastUpdateCheck") } }
    /// A newer release found by the last check.
    private(set) var pending: ReleaseInfo?
    /// A newer release downloaded and verified, waiting for an unlocked moment (or a click).
    private(set) var staged: UpdateInstaller.Staged?
    /// A check or an install is running.
    private(set) var busy = false

    let current: AppVersion?
    private let defaults: UserDefaults
    private let backend: UpdateBackend
    private let prompts: UpdatePrompts
    var autoCheck: () -> Bool
    var autoInstall: () -> Bool
    /// False while locked or while the unlock prompt is up.
    var mayRelaunch: () -> Bool
    private var timer: Timer?

    init(backend: UpdateBackend, prompts: UpdatePrompts, current: AppVersion?, defaults: UserDefaults = .standard,
         autoCheck: @escaping () -> Bool, autoInstall: @escaping () -> Bool, mayRelaunch: @escaping () -> Bool) {
        self.backend = backend
        self.prompts = prompts
        self.current = current
        self.defaults = defaults
        self.autoCheck = autoCheck
        self.autoInstall = autoInstall
        self.mayRelaunch = mayRelaunch
        lastChecked = defaults.object(forKey: "lastUpdateCheck") as? Date
    }

    /// The app's own updater: GitHub, the real installer, alerts, the lock's phase.
    static func live(settings: UpdateSettings, phase: @escaping () -> LockPhase) -> Updater {
        let current = AppVersion(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
        let prompts = AlertPrompts(suppressed: { phase() != .unlocked })
        return Updater(backend: LiveUpdateBackend(current: current), prompts: prompts, current: current,
                       autoCheck: { settings.autoCheck },
                       autoInstall: { settings.autoCheck && settings.autoInstall },
                       mayRelaunch: { UpdateTiming.mayRelaunch(phase()) })
    }

    var statusText: String {
        let version = current?.description ?? "?"
        switch state {
        case .idle: return Strings.statusIdle(version, auto: autoCheck())
        case .checking: return Strings.statusChecking
        case .upToDate: return Strings.statusUpToDate(version)
        case .available(let v): return Strings.statusAvailable(v.description)
        case .downloading(let v): return Strings.statusDownloading(v.description)
        case .ready(let v): return Strings.statusReady(v.description, auto: autoInstall())
        case .failed(let why): return Strings.statusFailed(why)
        }
    }

    // MARK: Schedule

    func start() {
        // No cleanup of earlier runs here: see UpdateInstaller.workPrefix.
        timer?.invalidate()
        // Every minute: install a staged update if allowed; otherwise, is a daily check due?
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.tick() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self, self.autoCheck() else { return }
            Task { await self.check(userInitiated: false) }
        }
    }

    func tick() async {
        guard !busy else { return }
        if staged != nil {
            await commitIfAllowed(userInitiated: false)
        } else if autoCheck(), UpdateTiming.checkIsDue(last: lastChecked, now: Date()) {
            await check(userInitiated: false)
        }
    }

    // MARK: Check

    /// "Check for Updates…" passes `userInitiated` and gets an answer either way.
    func check(userInitiated: Bool) async {
        if staged != nil {
            // Already downloaded and verified: offer it rather than fetch again.
            if userInitiated, !busy, let release = pending, prompts.offer(release, current: current) {
                await commitIfAllowed(userInitiated: true)
            }
            return
        }
        guard !busy else {
            if userInitiated { prompts.inform(Strings.updateBusy, Strings.tryAgain) }
            return
        }
        busy = true
        state = .checking
        var offerNow: ReleaseInfo?
        do {
            let release = try await backend.fetchRelease()
            lastChecked = Date()
            if let current, release.version > current {
                pending = release
                state = .available(release.version)
                if userInitiated { offerNow = release }
            } else {
                pending = nil
                state = .upToDate
                if userInitiated { prompts.inform(Strings.upToDateTitle, Strings.upToDate(current?.description)) }
            }
        } catch {
            if !userInitiated { lastChecked = Date() }  // don't retry a failing feed every minute
            state = .failed(error.localizedDescription)
            if userInitiated { prompts.inform(Strings.checkFailedTitle, error.localizedDescription) }
        }
        busy = false

        if let release = offerNow {
            if prompts.offer(release, current: current) { await install(release, userInitiated: true) }
        } else if let release = pending, !userInitiated, autoInstall() {
            // Download and verify now; the swap waits for an unlocked moment.
            await install(release, userInitiated: false)
        }
    }

    // MARK: Install

    /// "Install … and Relaunch" from the menu.
    func installPending() async {
        if staged != nil { await commitIfAllowed(userInitiated: true); return }
        guard let pending else { return }
        await install(pending, userInitiated: true)
    }

    /// Downloads, verifies and stages `release`, then commits it if allowed.
    func install(_ release: ReleaseInfo, userInitiated: Bool) async {
        guard !busy, staged == nil else { return }
        busy = true
        do {
            try backend.checkReplaceable()
            state = .downloading(release.version)
            let s = try await backend.prepare(release, current: current)
            staged = s
            state = .ready(s.version)
        } catch {
            busy = false
            fail(error, userInitiated: userInitiated)
            return
        }
        busy = false
        await commitIfAllowed(userInitiated: userInitiated)
    }

    /// Whether the swap and relaunch may happen now. A click in the menu stands in for
    /// "install automatically", never for "unlocked".
    private func allowed(userInitiated: Bool) -> Bool {
        mayRelaunch() && (userInitiated || autoInstall())
    }

    /// Puts the staged update in, in this order:
    /// 1. a first look at the gate, so a locked minute costs nothing;
    /// 2. the slow re-verification of the staged app;
    /// 3. the final go-ahead on the main actor: unlocked, and (automatic only) automatic installs
    ///    on. Nothing slow comes after it;
    /// 4. the exchange, then the relaunch.
    /// If the final go-ahead refuses, the verified update stays staged for a later minute.
    func commitIfAllowed(userInitiated: Bool) async {
        guard let s = staged, !busy else { return }
        if !allowed(userInitiated: userInitiated) {
            state = .ready(s.version)
            if userInitiated, !mayRelaunch() { prompts.inform(Strings.installFailedTitle, Strings.unlockFirst) }
            return
        }
        busy = true
        do {
            try await backend.reverify(s)
        } catch {
            busy = false
            backend.discard(s, committed: false)
            staged = nil
            fail(error, userInitiated: userInitiated)
            return
        }
        guard staged == s else { busy = false; return }  // discarded meanwhile (quitting)
        if !allowed(userInitiated: userInitiated) {
            busy = false
            state = .ready(s.version)
            return
        }
        do {
            try backend.swap(s)
        } catch {
            busy = false
            backend.discard(s, committed: false)
            staged = nil
            fail(error, userInitiated: userInitiated)
            return
        }
        backend.discard(s, committed: true)
        staged = nil
        NSLog("Latch: installed %@, relaunching", s.version.description)
        backend.relaunch()
    }

    private func fail(_ error: Error, userInitiated: Bool) {
        state = .failed(error.localizedDescription)
        NSLog("Latch: update failed: %@", error.localizedDescription)
        // An automatic install that can't happen stops trying until the next check.
        pending = nil
        if userInitiated { prompts.inform(Strings.installFailedTitle, error.localizedDescription) }
    }

    /// Removes a staged update the app no longer needs (at quit).
    func discardStaged() {
        if let staged { backend.discard(staged, committed: false) }
        staged = nil
    }

    // MARK: Relaunch

    /// Opens the app at `url` once this process has exited, then quits.
    static func relaunch(_ url: URL) {
        do { try startRelauncher(waitingFor: ProcessInfo.processInfo.processIdentifier, open: url) } catch {
            NSLog("Latch: relaunch failed: %@", error.localizedDescription)
            return
        }
        NSApp.terminate(nil)
    }

    /// Starts a shell that waits for `pid` to exit, then runs `opener` on `url`. It
    /// outlives this process. The path is passed as an argument, never spliced into the script.
    @discardableResult
    nonisolated static func startRelauncher(waitingFor pid: Int32, open url: URL, opener: String = "/usr/bin/open") throws -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while /bin/kill -0 \(pid) 2>/dev/null; do /bin/sleep 0.2; done; exec \"$1\" \"$0\"", url.path, opener]
        try p.run()
        return p
    }
}

// MARK: The real thing

@MainActor
final class LiveUpdateBackend: UpdateBackend {
    private var installer = UpdateInstaller()
    private let feed: URL
    private let app = Bundle.main.bundleURL

    init(current: AppVersion?) {
        installer.userAgent = "Latch/\(current?.description ?? "unknown")"
        feed = Self.feedURL()
    }

    /// `--update-feed <url>` points a debug build at a local feed (a file URL to JSON in
    /// the shape of GitHub's `releases/latest`). Release builds always use GitHub.
    private static func feedURL() -> URL {
        #if DEBUG
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--update-feed"), i + 1 < args.count {
            let s = args[i + 1]
            return URL(string: s).flatMap { $0.scheme == nil ? nil : $0 } ?? URL(fileURLWithPath: s)
        }
        #endif
        return UpdateFeed.latestURL
    }

    func fetchRelease() async throws -> ReleaseInfo {
        let installer = self.installer, feed = self.feed
        return try await Task.detached { try await installer.fetchRelease(from: feed) }.value
    }

    func prepare(_ release: ReleaseInfo, current: AppVersion?) async throws -> UpdateInstaller.Staged {
        let installer = self.installer, app = self.app
        return try await Task.detached { try await installer.prepare(release, over: app, current: current) }.value
    }

    func reverify(_ staged: UpdateInstaller.Staged) async throws {
        let installer = self.installer
        try await Task.detached { try installer.reverify(staged) }.value
    }

    func swap(_ staged: UpdateInstaller.Staged) throws { try installer.swap(staged) }

    func discard(_ staged: UpdateInstaller.Staged, committed: Bool) {
        UpdateInstaller.discard(staged, committed: committed)
    }

    func checkReplaceable() throws { try UpdateInstaller.checkReplaceable(app) }
    func relaunch() { Updater.relaunch(app) }
}

@MainActor
final class AlertPrompts: UpdatePrompts {
    /// True while locked: a modal alert then could never be clicked away, so none is shown, and an
    /// offer counts as "Not Now". (A check started just before locking can finish after it.)
    private let suppressed: () -> Bool
    init(suppressed: @escaping () -> Bool) { self.suppressed = suppressed }

    func inform(_ title: String, _ text: String) {
        guard !suppressed() else { NSLog("Latch: not shown while locked: %@ %@", title, text); return }
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    func offer(_ release: ReleaseInfo, current: AppVersion?) -> Bool {
        guard !suppressed() else { return false }
        let a = NSAlert()
        a.messageText = Strings.updateAvailableTitle(release.version.description)
        a.informativeText = Strings.updateAvailable(current?.description)
        a.addButton(withTitle: Strings.installAndRelaunchButton)
        a.addButton(withTitle: Strings.notNow)
        a.addButton(withTitle: Strings.releaseNotes)
        NSApp.activate(ignoringOtherApps: true)
        switch a.runModal() {
        case .alertFirstButtonReturn: return true
        case .alertThirdButtonReturn:
            // Built from the repository and the validated tag; never a URL from the feed.
            NSWorkspace.shared.open(release.page)
            return false
        default: return false
        }
    }
}
