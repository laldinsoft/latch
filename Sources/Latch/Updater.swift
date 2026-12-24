import AppKit
import Foundation
import LatchCore

// Ported from Curtain's updater after its QA (eaf2b24), with Latch's gate in place of the curtain's.

/// What the updater needs from the outside, so its order of operations can be tested
/// with stand-ins.
@MainActor
protocol UpdateBackend: AnyObject {
    func fetchRelease() async throws -> ReleaseInfo
    /// Download, verify and stage; the installed app is untouched.
    func prepare(_ release: ReleaseInfo, current: AppVersion?) async throws -> UpdateInstaller.Staged
    /// Check the staged app again. Slow (signature and Gatekeeper), so it runs before
    /// the final go-ahead. Returns the staged folder as verified.
    func reverify(_ staged: UpdateInstaller.Staged) async throws -> UpdateInstaller.Verified
    /// Only the exchange. Quick and synchronous: called straight after the final go-ahead.
    /// Refuses a staged folder other than the one `reverify` checked.
    func swap(_ staged: UpdateInstaller.Staged, verified: UpdateInstaller.Verified) throws
    /// After an exchange, moves what came out to the Trash; otherwise removes the staging.
    @discardableResult
    func discard(_ staged: UpdateInstaller.Staged, committed: Bool) -> UpdateInstaller.Cleanup
    func checkReplaceable() throws
    /// Starts the new copy and quits. False if it couldn't, leaving this process running.
    func relaunch() -> Bool
}

/// How an offer window was answered.
enum OfferAnswer: Equatable, Sendable {
    /// Install and Relaunch, with the lock count read in the button's own callback (QA, round 4): a
    /// lock asked for before the answer is acted on then counts as after the click.
    case install(click: Int)
    /// Not Now: the user's own choice not to install now.
    case later
    /// Release Notes: like Not Now, and the page opens if Latch may still show a window.
    case releaseNotes
    /// Closed because a lock started: no answer at all.
    case dismissed
}

/// The update windows. Neither is modal: a modal loop would hold up the lock's own work, so
/// each window answers later, and `dismissAll` closes them all (an offer then answers
/// `.dismissed`) the moment a lock is asked for. Replaced in tests.
@MainActor
protocol UpdatePrompts: AnyObject {
    func inform(_ title: String, _ text: String)
    func offer(_ release: ReleaseInfo, current: AppVersion?) async -> OfferAnswer
    func dismissAll()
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
/// "Check for Updates…".
///
/// One operation at a time: a check, an offer or an install holds `busy`, and the other
/// waits its turn (it is refused, not queued).
///
/// Nothing visible happens unless Latch is unlocked, with no prompt up and no lock asked for: a
/// relaunch quits Latch, and quitting lets go of the input.
/// - Windows appear only when `canAct()`.
/// - An install the user asks for goes ahead at once, provided no lock has been asked for or
///   started since the click (`lockCount()` is unchanged).
/// - Any other install, automatic or held, waits for `isQuiet()`: `canAct`, and unlocked for a minute.
/// - A held click is approval for the version clicked; Not Now withdraws it, and for a day
///   also holds back an automatic install of that version.
/// Each install prepares in the background (off the main thread and nowhere near the event tap),
/// then asks again, on the main actor and with nothing awaited in between, whether it may swap and
/// relaunch. If not, the verified update stays staged and goes in at the next quiet minute.
@MainActor
final class Updater {
    enum State: Equatable {
        case idle, checking, upToDate, available(AppVersion), downloading(AppVersion), ready(AppVersion), failed(String)
        /// Swapped in; this process is still the old copy until it restarts.
        case installed(AppVersion)
    }

    private(set) var state: State = .idle
    private(set) var lastChecked: Date? { didSet { defaults.set(lastChecked, forKey: "lastUpdateCheck") } }
    /// A newer release found by the last check.
    private(set) var pending: ReleaseInfo?
    /// A newer release downloaded and verified, waiting for its moment (or a click).
    private(set) var staged: UpdateInstaller.Staged?
    /// The last check succeeded (a waiting copy is then always that check's release). False
    /// after a failed check: a waiting copy then goes in only on a fresh click, until a check succeeds.
    private(set) var confirmed = false
    /// The user's click on Install: for which version, and the lock count at that moment. It goes in
    /// straight away only if no lock has been asked for since; otherwise at the next quiet minute,
    /// even with automatic installs off.
    struct Approval: Equatable {
        let version: AppVersion
        let locks: Int
    }
    private(set) var approval: Approval?
    var approved: Bool { approval != nil }
    /// Not Now, per version: when each was declined (UserDefaults `declinedUpdates`, so it outlasts a
    /// restart). For a day the version isn't installed by itself; a click on Install for it ends that.
    static let declineHold: TimeInterval = 24 * 3600
    private var declines: [String: Date] {
        get { defaults.dictionary(forKey: "declinedUpdates") as? [String: Date] ?? [:] }
        set { defaults.set(newValue.filter { isWithinHold($0.value) }, forKey: "declinedUpdates") }
    }
    private func isWithinHold(_ at: Date) -> Bool { now().timeIntervalSince(at) < Self.declineHold }
    /// Whether the user said Not Now to `version` within the last day.
    func isDeclined(_ version: AppVersion) -> Bool { declines[version.description].map(isWithinHold) ?? false }
    /// A version that `allowed` would let go in by itself, apart from the gate.
    private func installsByItself(_ v: AppVersion) -> Bool {
        approval?.version == v || (autoInstall() && !isDeclined(v))
    }
    /// A check, an offer or an install is running.
    private(set) var busy = false
    /// The version swapped in on disk. Once set, nothing else is checked or exchanged.
    private(set) var installed: AppVersion?
    /// Where the copy an update replaced was left, when the Trash refused it. Kept across the
    /// restart, and shown until nothing is at that path any more.
    private(set) var leftover: String? { didSet { defaults.set(leftover, forKey: "updateLeftover") } }

    let current: AppVersion?
    private let defaults: UserDefaults
    private let backend: UpdateBackend
    private let prompts: UpdatePrompts
    var autoCheck: () -> Bool
    var autoInstall: () -> Bool
    /// Unlocked, no prompt, no lock asked for: a window, or an install the user is waiting on.
    var canAct: () -> Bool
    /// `canAct`, and unlocked for a minute: any other install.
    var isQuiet: () -> Bool
    /// How many locks have been asked for or started since launch.
    var lockCount: () -> Int
    /// The wall clock, for the daily check and Not Now; tests move it.
    var now: () -> Date = Date.init
    /// Opens a release's page; tests record it instead.
    var openPage: (URL) -> Void = { NSWorkspace.shared.open($0) }
    private var timer: Timer?

    init(backend: UpdateBackend, prompts: UpdatePrompts, current: AppVersion?, defaults: UserDefaults = .standard,
         autoCheck: @escaping () -> Bool, autoInstall: @escaping () -> Bool,
         canAct: @escaping () -> Bool, isQuiet: @escaping () -> Bool, lockCount: @escaping () -> Int = { 0 }) {
        self.backend = backend
        self.prompts = prompts
        self.current = current
        self.defaults = defaults
        self.autoCheck = autoCheck
        self.autoInstall = autoInstall
        self.canAct = canAct
        self.isQuiet = isQuiet
        self.lockCount = lockCount
        lastChecked = defaults.object(forKey: "lastUpdateCheck") as? Date
        leftover = defaults.string(forKey: "updateLeftover").flatMap { Self.mayExist($0) ? $0 : nil }
    }

    /// The app's own updater: GitHub, the real installer, the update windows.
    static func live(settings: UpdateSettings, prompts: UpdatePrompts, canAct: @escaping () -> Bool,
                     isQuiet: @escaping () -> Bool, lockCount: @escaping () -> Int) -> Updater {
        let current = AppVersion(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
        return Updater(backend: LiveUpdateBackend(current: current), prompts: prompts, current: current,
                       autoCheck: { settings.autoCheck },
                       autoInstall: { settings.autoCheck && settings.autoInstall },
                       canAct: canAct, isQuiet: isQuiet, lockCount: lockCount)
    }

    var statusText: String {
        guard let leftover, Self.mayExist(leftover) else { return stateText }
        return Strings.statusWithLeftover(stateText, leftover)
    }

    /// False only when nothing is certainly at `path`; a lookup that fails otherwise counts as there.
    nonisolated static func mayExist(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 || errno != ENOENT
    }

    private var stateText: String {
        let version = current?.description ?? "?"
        let checked = lastChecked.map { Strings.checkedSuffix($0.formatted(date: .abbreviated, time: .shortened)) } ?? ""
        switch state {
        case .idle: return Strings.statusIdle(version, auto: autoCheck(), checked: checked)
        case .checking: return Strings.statusChecking
        case .upToDate: return Strings.statusUpToDate(version, checked: checked)
        case .available(let v): return Strings.statusAvailable(v.description, checked: checked)
        case .downloading(let v): return Strings.statusDownloading(v.description)
        case .ready(let v):
            if !confirmed { return Strings.statusReadyUnconfirmed(v.description) }
            return Strings.statusReady(v.description, auto: installsByItself(v))
        case .failed(let why): return Strings.statusFailed(why)
        case .installed(let v): return Strings.statusInstalled(v.description)
        }
    }

    // MARK: Schedule

    func start() {
        // No cleanup of earlier runs here: see UpdateInstaller.workPrefix.
        timer?.invalidate()
        // Every minute: a due check, then a staged update if the moment allows.
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.tick() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self, self.autoCheck() else { return }
            Task { await self.check(userInitiated: false) }
        }
    }

    /// A due check runs first, so a copy that has waited past a check can't go in on stale
    /// information; then a waiting copy goes in if it may. After a failed check the waiting copy
    /// isn't confirmed, so it waits, and the check is retried hourly instead of daily.
    func tick() async {
        guard !busy, installed == nil else { return }
        if checkIsDue { await check(userInitiated: false) }
        guard !busy, installed == nil else { return }
        if staged != nil { await commitIfAllowed(click: nil) }
    }

    static let unconfirmedRetry: TimeInterval = 3600

    private var checkIsDue: Bool {
        let interval: TimeInterval = staged != nil && !confirmed ? Self.unconfirmedRetry : 24 * 3600
        return autoCheck() && UpdateTiming.checkIsDue(last: lastChecked, now: now(), interval: interval)
    }

    // MARK: Windows

    /// Tells the user something, if Latch may show a window; otherwise the menu's status line says it.
    private func inform(_ title: String, _ text: String) {
        guard canAct() else { return }
        prompts.inform(title, text)
    }

    /// Offers `release`, if Latch may show a window. Holds `busy` while the window is up.
    /// Not Now withdraws any earlier click; a window closed by a lock changes nothing.
    private func offer(_ release: ReleaseInfo) async -> OfferAnswer {
        guard canAct(), !busy else { return .dismissed }
        busy = true
        var answer = await prompts.offer(release, current: current)
        busy = false
        if answer == .releaseNotes {
            // The gate again: a lock may have been asked for since the click (QA, round 4). Built from
            // the repository and the validated tag; never a URL from the feed.
            if canAct() { openPage(release.page) }
            answer = .later
        }
        if answer == .later {
            approval = nil
            declines[release.version.description] = now()
        }
        return answer
    }

    // MARK: Check

    /// "Check for Updates…" passes `userInitiated` and gets an answer either way.
    ///
    /// The feed is read even when a copy is already waiting: if the latest release is that copy,
    /// it is offered again; if it is newer (superseded) or no longer the latest (withdrawn), the
    /// waiting copy is discarded and the latest release takes its place.
    func check(userInitiated: Bool) async {
        if let installed {
            if userInitiated { informRestart(installed) }
            return
        }
        guard !busy else {
            if userInitiated { inform(Strings.updateBusy, Strings.tryAgain) }
            return
        }
        busy = true
        state = .checking
        let release: ReleaseInfo
        do {
            release = try await backend.fetchRelease()
            lastChecked = now()
            confirmed = true
        } catch {
            if !userInitiated { lastChecked = now() }  // don't retry a failing feed every minute
            busy = false
            // A waiting copy isn't installed by itself again until a check succeeds.
            confirmed = false
            state = .failed(error.localizedDescription)
            if userInitiated { inform(Strings.checkFailedTitle, error.localizedDescription) }
            return
        }
        busy = false

        if let s = staged {
            if s.version == release.version {
                pending = release
                state = .ready(s.version)
                if userInitiated, case .install(let click) = await offer(release) { await commitIfAllowed(click: click) }
                return
            }
            // Superseded or withdrawn: the waiting copy is ours to remove, and any go-ahead was for it.
            dropStaged()
        }

        if let current, release.version > current {
            pending = release
            state = .available(release.version)
            if userInitiated {
                if case .install(let click) = await offer(release) { await install(release, click: click) }
            } else if autoInstall() {
                // Download and verify now; the swap waits for its moment.
                await install(release, click: nil)
            }
        } else {
            pending = nil
            state = .upToDate
            if userInitiated { inform(Strings.upToDateTitle, Strings.upToDate(current?.description)) }
        }
    }

    private func dropStaged() {
        if let staged { backend.discard(staged, committed: false) }
        staged = nil
        approval = nil
    }

    // MARK: Install

    /// "Install X and Relaunch" from the menu, where `shown` is the X on the item. If the offer has
    /// changed since the menu was drawn, the current one is offered in a window instead, so a click
    /// never installs a version the user didn't see.
    /// `click` is `lockCount()` read at the click itself, when the caller has it.
    func installPending(shown: AppVersion? = nil, click clickedAt: Int? = nil) async {
        if let installed { informRestart(installed); return }
        let offered = staged?.version ?? pending?.version
        var click = clickedAt ?? lockCount()
        if let shown, shown != offered {
            guard let release = pending, release.version == offered,
                  case .install(let inWindow) = await offer(release) else { return }
            click = inWindow
        }
        if staged != nil { await commitIfAllowed(click: click); return }
        guard let pending else { return }
        await install(pending, click: click)
    }

    /// Downloads, verifies and stages `release`, then commits it if allowed. `click` is
    /// `lockCount()` at the user's click, or nil for an automatic install.
    func install(_ release: ReleaseInfo, click: Int?) async {
        let userInitiated = click != nil
        guard !busy, staged == nil, installed == nil else { return }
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
        await commitIfAllowed(click: click)
    }

    /// Whether the staged `s` may go in now:
    /// - a click with no lock asked for since needs only `canAct`;
    /// - anything else needs a quiet minute, the last check to have confirmed this version, and
    ///   either the user's click for this version or automatic installs (not for a version declined
    ///   within the last day).
    private func allowed(_ s: UpdateInstaller.Staged, click: Int?) -> Bool {
        if click != nil, approval?.version == s.version, approval?.locks == lockCount(), canAct() { return true }
        return confirmed && installsByItself(s.version) && isQuiet()
    }

    /// Puts the staged update in, in this order:
    /// 1. a first look at the gate, so a locked minute costs nothing;
    /// 2. the slow re-verification of the staged app, off the main thread;
    /// 3. the final go-ahead on the main actor. Nothing slow comes after it;
    /// 4. the exchange, then the relaunch.
    /// If the final go-ahead refuses, the verified update stays staged for the next quiet minute.
    /// A click that is refused counts as the user's go-ahead for later, for this version.
    func commitIfAllowed(click: Int?) async {
        let userInitiated = click != nil
        guard let s = staged, !busy, installed == nil else { return }
        if let click {
            approval = Approval(version: s.version, locks: click)
            declines[s.version.description] = nil
        }
        guard allowed(s, click: click) else { state = .ready(s.version); return }
        busy = true
        let verified: UpdateInstaller.Verified
        do {
            verified = try await backend.reverify(s)
        } catch {
            busy = false
            backend.discard(s, committed: false)
            staged = nil
            fail(error, userInitiated: userInitiated)
            return
        }
        guard staged == s else { busy = false; return }  // discarded meanwhile (quitting, superseded)
        if click == nil, checkIsDue {
            // The check fell due while this copy was being verified: check first, install after.
            busy = false
            state = .ready(s.version)
            await check(userInitiated: false)
            await commitIfAllowed(click: nil)
            return
        }
        guard allowed(s, click: click) else {
            busy = false
            state = .ready(s.version)
            return
        }
        do {
            try backend.swap(s, verified: verified)
        } catch {
            busy = false
            backend.discard(s, committed: false)
            staged = nil
            fail(error, userInitiated: userInitiated)
            return
        }
        // The copy on disk is now the new version: nothing more is exchanged from here on. What came
        // out goes to the Trash; if it couldn't, say where it is (here and after the restart).
        if case .left(let url, _) = backend.discard(s, committed: true) { leftover = url.path }
        staged = nil
        pending = nil
        approval = nil
        installed = s.version
        state = .installed(s.version)
        busy = false
        NSLog("Latch: installed %@, relaunching", s.version.description)
        if !backend.relaunch() { informRestart(s.version) }
    }

    private func informRestart(_ version: AppVersion) {
        inform(Strings.installedTitle(version.description), Strings.installedReopen)
    }

    private func fail(_ error: Error, userInitiated: Bool) {
        state = .failed(error.localizedDescription)
        NSLog("Latch: update failed: %@", error.localizedDescription)
        pending = nil
        approval = nil
        if userInitiated { inform(Strings.installFailedTitle, error.localizedDescription) }
    }

    /// Removes a staged update the app no longer needs (at quit).
    func discardStaged() {
        if let staged { backend.discard(staged, committed: false) }
        staged = nil
    }

    // MARK: Relaunch

    /// Opens the app at `url` once this process has exited, then quits. Called only while
    /// unlocked. False if the helper that reopens the app couldn't start; the app then keeps running.
    static func relaunch(_ url: URL) -> Bool {
        do { try startRelauncher(waitingFor: ProcessInfo.processInfo.processIdentifier, open: url) } catch {
            NSLog("Latch: relaunch failed: %@", error.localizedDescription)
            return false
        }
        NSApp.terminate(nil)
        return true
    }

    /// Starts a shell that waits for `pid` to exit, then runs `opener` on `url`. It outlives this
    /// process. The path is passed as an argument, never spliced into the script.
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
    /// The copy this process was started from, as it was at launch. Only this is ever replaced.
    private let target = UpdateInstaller.Target.running()

    init(current: AppVersion?) {
        installer.userAgent = "Latch/\(current?.description ?? "unknown")"
        feed = Self.feedURL()
    }

    /// `--update-feed <url>` points a debug build at a local feed (a file URL to JSON in the shape
    /// of GitHub's `releases/latest`). Release builds always use GitHub.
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
        guard let target else { throw UpdateInstaller.Failure.notTheRunningCopy }
        let installer = self.installer
        return try await Task.detached { try await installer.prepare(release, over: target, current: current) }.value
    }

    func reverify(_ staged: UpdateInstaller.Staged) async throws -> UpdateInstaller.Verified {
        let installer = self.installer
        return try await Task.detached { try installer.reverify(staged) }.value
    }

    func swap(_ staged: UpdateInstaller.Staged, verified: UpdateInstaller.Verified) throws {
        try installer.swap(staged, verified: verified)
    }

    func discard(_ staged: UpdateInstaller.Staged, committed: Bool) -> UpdateInstaller.Cleanup {
        installer.discard(staged, committed: committed)
    }

    func checkReplaceable() throws { try UpdateInstaller.checkTarget(target) }
    func relaunch() -> Bool { Updater.relaunch(app) }
}

/// The update windows: an `NSAlert`'s panel shown without a modal loop, its buttons wired to this object.
@MainActor
final class AlertPrompts: NSObject, UpdatePrompts {
    private struct Shown {
        let alert: NSAlert
        let answer: (Int) -> Void
    }

    private var shown: [ObjectIdentifier: Shown] = [:]
    /// Puts a window on screen; tests replace it so nothing appears.
    var present: (NSWindow) -> Void = { window in
        NSApp.activate()
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    /// The windows on screen now.
    var windows: [NSWindow] { shown.values.map(\.alert.window) }

    func inform(_ title: String, _ text: String) {
        // One message at a time: a newer one replaces an older one.
        for (key, s) in shown where s.alert.buttons.count == 1 { close(key, s, answer: 0) }
        show(title, text, buttons: [Strings.ok]) { _ in }
    }

    /// The updater's lock count, read in the button's own callback.
    var lockCount: () -> Int = { 0 }

    /// Install and Relaunch answers `.install`, Not Now `.later`, Release Notes `.releaseNotes` (the
    /// updater opens the page, if it may).
    func offer(_ release: ReleaseInfo, current: AppVersion?) async -> OfferAnswer {
        let answer: OfferAnswer = await withCheckedContinuation { done in
            show(Strings.updateAvailableTitle(release.version.description), Strings.updateAvailable(current?.description),
                 buttons: [Strings.installAndRelaunchButton, Strings.notNow, Strings.releaseNotes]) { [unowned self] tag in
                // Runs inside the click itself, before anything else can happen.
                switch tag {
                case 0: done.resume(returning: .install(click: self.lockCount()))
                case 2: done.resume(returning: .releaseNotes)
                case Self.dismissedAnswer: done.resume(returning: .dismissed)
                default: done.resume(returning: .later)
                }
            }
        }
        return answer
    }

    private static let dismissedAnswer = -1

    /// Closes every update window; an open offer answers `.dismissed`, which is no answer.
    func dismissAll() {
        for (key, s) in shown { close(key, s, answer: Self.dismissedAnswer) }
    }

    private func show(_ title: String, _ text: String, buttons: [String], answer: @escaping (Int) -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        for (i, title) in buttons.enumerated() {
            let button = alert.addButton(withTitle: title)
            button.tag = i
            button.target = self
            button.action = #selector(clicked(_:))
        }
        // Esc (and ⌘.) answers "Not Now" on an offer, "OK" on a message.
        if buttons.count > 1 { alert.buttons[1].keyEquivalent = "\u{1b}" }
        alert.layout()
        shown[ObjectIdentifier(alert.window)] = Shown(alert: alert, answer: answer)
        present(alert.window)
    }

    @objc private func clicked(_ sender: NSButton) {
        guard let window = sender.window, let s = shown[ObjectIdentifier(window)] else { return }
        close(ObjectIdentifier(window), s, answer: sender.tag)
    }

    private func close(_ key: ObjectIdentifier, _ s: Shown, answer: Int) {
        shown[key] = nil
        s.alert.window.orderOut(nil)
        s.answer(answer)
    }
}
