import Foundation
import LatchCore
import XCTest
@testable import Latch

/// The updater's order of operations, with the network, files and relaunch replaced by stand-ins
/// that can be held mid-way. Ported from Trading Clock; the quiet-hours gate is now "unlocked".
@MainActor
final class FakeBackend: UpdateBackend {
    var release: ReleaseInfo
    var holdFetch = false, holdPrepare = false, holdReverify = false
    private(set) var fetchHold: CheckedContinuation<Void, Never>?
    private(set) var prepareHold: CheckedContinuation<Void, Never>?
    private(set) var reverifyHold: CheckedContinuation<Void, Never>?
    /// `commits` counts swaps: the moment the installed app changes.
    var fetches = 0, prepares = 0, reverifies = 0, commits = 0, relaunches = 0
    var discards: [Bool] = []
    var commitError: Error?
    var reverifyError: Error?

    init(version: String = "0.2.0") {
        let json = """
        {"tag_name": "v\(version)", "assets": [
          {"name": "Latch.dmg", "browser_download_url": "https://github.com/laldinsoft/latch/releases/download/v\(version)/Latch.dmg"},
          {"name": "Latch.dmg.sha256", "browser_download_url": "https://github.com/laldinsoft/latch/releases/download/v\(version)/Latch.dmg.sha256"}]}
        """
        release = try! UpdateFeed.parse(Data(json.utf8))
    }

    func fetchRelease() async throws -> ReleaseInfo {
        fetches += 1
        if holdFetch { await withCheckedContinuation { fetchHold = $0 } }
        return release
    }

    func prepare(_ release: ReleaseInfo, current: AppVersion?) async throws -> UpdateInstaller.Staged {
        prepares += 1
        if holdPrepare { await withCheckedContinuation { prepareHold = $0 } }
        let u = URL(fileURLWithPath: "/nonexistent/staging/Latch.app")
        return UpdateInstaller.Staged(version: release.version, app: u, folder: u.deletingLastPathComponent(),
                                      installed: URL(fileURLWithPath: "/nonexistent/Latch.app"), current: current)
    }

    func reverify(_ staged: UpdateInstaller.Staged) async throws {
        reverifies += 1
        if holdReverify { await withCheckedContinuation { reverifyHold = $0 } }
        if let reverifyError { throw reverifyError }
    }

    func swap(_ staged: UpdateInstaller.Staged) throws {
        commits += 1
        if let commitError { throw commitError }
    }

    func discard(_ staged: UpdateInstaller.Staged, committed: Bool) { discards.append(committed) }
    func checkReplaceable() throws {}
    func relaunch() { relaunches += 1 }

    func resumeFetch() { let c = fetchHold; fetchHold = nil; c?.resume() }
    func resumePrepare() { let c = prepareHold; prepareHold = nil; c?.resume() }
    func resumeReverify() { let c = reverifyHold; reverifyHold = nil; c?.resume() }
}

@MainActor
final class FakePrompts: UpdatePrompts {
    var accepts = true
    var informed: [String] = []
    var informedText: [String] = []
    var offers = 0
    func inform(_ title: String, _ text: String) { informed.append(title); informedText.append(text) }
    func offer(_ release: ReleaseInfo, current: AppVersion?) -> Bool { offers += 1; return accepts }
}

@MainActor
final class UpdaterTests: XCTestCase {
    private let suite = "com.laldinsoft.latch.tests.updater"
    private var backend: FakeBackend!
    private var prompts: FakePrompts!
    private var autoInstall = true
    private var phase = LockPhase.unlocked

    override func setUp() async throws {
        UserDefaults(suiteName: suite)!.removePersistentDomain(forName: suite)
        backend = FakeBackend()
        prompts = FakePrompts()
        autoInstall = true
        phase = .unlocked
    }

    override func tearDown() async throws { UserDefaults(suiteName: suite)!.removePersistentDomain(forName: suite) }

    private func makeUpdater() -> Updater {
        Updater(backend: backend, prompts: prompts, current: AppVersion("0.1.0"), defaults: UserDefaults(suiteName: suite)!,
                autoCheck: { true }, autoInstall: { [unowned self] in self.autoInstall },
                mayRelaunch: { [unowned self] in UpdateTiming.mayRelaunch(self.phase) })
    }

    private func until(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<1000 where !condition() { await Task.yield() }
        XCTAssertTrue(condition(), "timed out", file: file, line: line)
    }

    // MARK: The lock gate

    func testNothingIsSwappedWhileLocked() async {
        phase = .locked
        let u = makeUpdater()
        await u.check(userInitiated: false)
        XCTAssertNotNil(u.staged, "downloaded and verified while locked")
        XCTAssertEqual(backend.reverifies, 0, "a locked minute costs no verification")
        XCTAssertEqual(backend.commits, 0)
        XCTAssertEqual(backend.relaunches, 0)
        await u.tick()
        XCTAssertEqual(backend.commits, 0)
        phase = .authenticating(attempt: 1)
        await u.tick()
        XCTAssertEqual(backend.commits, 0, "nor while the prompt is up")
        phase = .unlocked
        await u.tick()
        XCTAssertEqual(backend.commits, 1)
        XCTAssertEqual(backend.relaunches, 1)
    }

    /// The menu is only reachable by software while locked, but even a manual install waits.
    func testAManualInstallWhileLockedWaitsAndSaysWhy() async {
        autoInstall = false
        let u = makeUpdater()
        await u.check(userInitiated: false)
        phase = .locked
        await u.installPending()
        XCTAssertNotNil(u.staged)
        XCTAssertEqual(backend.commits, 0)
        XCTAssertEqual(prompts.informedText.last, Strings.unlockFirst)
        phase = .unlocked
        await u.installPending()
        XCTAssertEqual(backend.commits, 1)
        XCTAssertEqual(backend.relaunches, 1)
    }

    /// Locked *while* the staged app is re-verified: the final go-ahead comes after that.
    func testLockingDuringCommitTimeVerificationKeepsItStaged() async {
        let u = makeUpdater()
        phase = .locked
        await u.check(userInitiated: false)
        phase = .unlocked
        backend.holdReverify = true
        let tick = Task { await u.tick() }
        await until { backend.reverifyHold != nil }
        phase = .locked
        backend.resumeReverify()
        await tick.value
        XCTAssertEqual(backend.reverifies, 1)
        XCTAssertEqual(backend.commits, 0, "no swap once locked")
        XCTAssertEqual(backend.relaunches, 0)
        XCTAssertNotNil(u.staged)
        XCTAssertFalse(u.busy)
        backend.holdReverify = false
        phase = .unlocked
        await u.tick()
        XCTAssertEqual(backend.reverifies, 2, "verified again before the later swap")
        XCTAssertEqual(backend.commits, 1)
    }

    func testAManualInstallLockedDuringVerificationWaitsToo() async {
        autoInstall = false
        let u = makeUpdater()
        await u.check(userInitiated: false)
        backend.holdReverify = true
        backend.holdPrepare = false
        let install = Task { await u.installPending() }
        await until { backend.reverifyHold != nil }
        phase = .locked
        backend.resumeReverify()
        await install.value
        XCTAssertEqual(backend.commits, 0)
        XCTAssertNotNil(u.staged)
    }

    // MARK: One operation at a time (from Trading Clock)

    func testInstallIsRefusedWhileACheckIsRunning() async {
        autoInstall = false
        let u = makeUpdater()
        await u.check(userInitiated: false)
        XCTAssertNotNil(u.pending)
        backend.holdFetch = true
        let check = Task { await u.check(userInitiated: false) }
        await until { backend.fetchHold != nil }
        XCTAssertTrue(u.busy)
        await u.installPending()
        XCTAssertEqual(backend.prepares, 0, "no install starts while the check owns the updater")
        backend.resumeFetch()
        await check.value
        XCTAssertEqual(backend.prepares, 0)
        XCTAssertEqual(u.state, .available(AppVersion("0.2.0")!))
        XCTAssertFalse(u.busy)
    }

    func testAStaleCheckCannotOverwriteAnInstall() async {
        autoInstall = false
        let u = makeUpdater()
        await u.check(userInitiated: false)
        backend.holdPrepare = true
        let install = Task { await u.installPending() }
        await until { backend.prepareHold != nil }
        await u.check(userInitiated: false)
        await u.installPending()
        XCTAssertEqual(backend.fetches, 1, "the check was refused, not run")
        XCTAssertEqual(backend.prepares, 1)
        backend.resumePrepare()
        await install.value
        XCTAssertEqual(backend.commits, 1)
        XCTAssertEqual(backend.relaunches, 1, "exactly one relaunch")
    }

    func testAManualCheckDuringAnInstallSaysSo() async {
        autoInstall = false
        let u = makeUpdater()
        await u.check(userInitiated: false)
        backend.holdPrepare = true
        let install = Task { await u.installPending() }
        await until { backend.prepareHold != nil }
        await u.check(userInitiated: true)
        XCTAssertEqual(prompts.informed, [Strings.updateBusy])
        backend.resumePrepare()
        await install.value
    }

    func testSwitchingOffDuringCommitTimeVerificationKeepsItStaged() async {
        let u = makeUpdater()
        phase = .locked
        await u.check(userInitiated: false)
        phase = .unlocked
        backend.holdReverify = true
        let tick = Task { await u.tick() }
        await until { backend.reverifyHold != nil }
        autoInstall = false
        backend.resumeReverify()
        await tick.value
        XCTAssertEqual(backend.commits, 0)
        XCTAssertNotNil(u.staged)
    }

    func testAFailedReverificationDropsTheStagedUpdate() async {
        backend.reverifyError = UpdateInstaller.Failure.untrustedApp("changed")
        let u = makeUpdater()
        await u.check(userInitiated: false)
        XCTAssertEqual(backend.commits, 0)
        XCTAssertEqual(backend.discards, [false])
        XCTAssertNil(u.staged)
        if case .failed = u.state {} else { XCTFail("\(u.state)") }
    }

    func testAnUnlockedAutomaticInstallGoesStraightIn() async {
        let u = makeUpdater()
        await u.check(userInitiated: false)
        XCTAssertEqual(backend.prepares, 1)
        XCTAssertEqual(backend.commits, 1)
        XCTAssertEqual(backend.relaunches, 1)
    }

    func testAutomaticInstallsOffWaitForTheMenu() async {
        autoInstall = false
        let u = makeUpdater()
        await u.check(userInitiated: false)
        XCTAssertEqual(backend.prepares, 0)
        await u.installPending()
        XCTAssertEqual(backend.commits, 1)
        XCTAssertEqual(backend.relaunches, 1)
    }

    func testAManualCheckOffersAndInstalls() async {
        autoInstall = false
        let u = makeUpdater()
        await u.check(userInitiated: true)
        XCTAssertEqual(prompts.offers, 1)
        XCTAssertEqual(backend.commits, 1)
        XCTAssertEqual(backend.relaunches, 1)
    }

    func testAFailedCommitKeepsThisCopyAndDropsStaging() async {
        backend.commitError = UpdateInstaller.Failure.swapUnsupported("/Applications")
        autoInstall = false
        let u = makeUpdater()
        await u.check(userInitiated: true)
        XCTAssertEqual(backend.relaunches, 0)
        XCTAssertEqual(backend.discards, [false])
        XCTAssertNil(u.staged)
        XCTAssertEqual(prompts.informed, [Strings.installFailedTitle])
    }

    func testUpToDate() async {
        backend = FakeBackend(version: "0.1.0")
        let u = makeUpdater()
        await u.check(userInitiated: true)
        XCTAssertEqual(u.state, .upToDate)
        XCTAssertEqual(prompts.informed, [Strings.upToDateTitle])
        XCTAssertEqual(backend.prepares, 0)
    }

    /// The real updater's `start()` deletes nothing (Trading Clock QA round 3, P1).
    func testStartDeletesNothing() throws {
        let fm = FileManager.default
        let prefixed = fm.temporaryDirectory.appendingPathComponent("\(UpdateInstaller.workPrefix)QA-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: prefixed, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: prefixed.appendingPathComponent("marker"))
        defer { try? fm.removeItem(at: prefixed) }
        let settings = UpdateSettings(defaults: UserDefaults(suiteName: suite)!)
        settings.autoCheck = false  // no real network check if the suite runs past 30 s
        let u = Updater.live(settings: settings, phase: { .unlocked })
        u.start()
        XCTAssertTrue(fm.fileExists(atPath: prefixed.appendingPathComponent("marker").path))
    }

    func testTheLiveGateFollowsTheLock() {
        var p = LockPhase.unlocked
        let u = Updater.live(settings: UpdateSettings(defaults: UserDefaults(suiteName: suite)!), phase: { p })
        XCTAssertTrue(u.mayRelaunch())
        p = .locked
        XCTAssertFalse(u.mayRelaunch())
        p = .authenticating(attempt: 1)
        XCTAssertFalse(u.mayRelaunch())
    }
}
