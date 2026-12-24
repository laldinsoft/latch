import AppKit
import Foundation
import LatchCore
import XCTest
@testable import Latch

/// Held installs, ported from Curtain's QA rounds (eaf2b24) with the lock in place of the curtain:
/// the gate in every phase, a lock during a manual install, and Not Now.
@MainActor
final class HeldInstallTests: XCTestCase {
    /// One updater with stand-ins, and a record of what the lock was doing at each swap and relaunch.
    @MainActor
    final class Rig: UpdateBackend {
        let b = FakeBackend(), c = FakeLock(), p = FakePrompts()
        var auto = false
        let suite = "com.laldinsoft.latch.tests.held." + UUID().uuidString
        var observed: [String] = []
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        lazy var u: Updater = restarted()

        /// A new updater on the same defaults (also the updater after a restart).
        func restarted() -> Updater {
            p.lockCount = { [unowned self] in c.locks }
            let u = Updater(backend: self, prompts: p, current: AppVersion("0.3.0"), defaults: UserDefaults(suiteName: suite)!,
                            autoCheck: { true }, autoInstall: { [unowned self] in auto },
                            canAct: { [unowned self] in c.canAct }, isQuiet: { [unowned self] in c.isQuiet },
                            lockCount: { [unowned self] in c.locks })
            u.now = { [unowned self] in clock }
            return u
        }

        func fetchRelease() async throws -> ReleaseInfo { try await b.fetchRelease() }
        func prepare(_ r: ReleaseInfo, current: AppVersion?) async throws -> UpdateInstaller.Staged { try await b.prepare(r, current: current) }
        func reverify(_ s: UpdateInstaller.Staged) async throws -> UpdateInstaller.Verified { try await b.reverify(s) }
        func swap(_ s: UpdateInstaller.Staged, verified: UpdateInstaller.Verified) throws {
            observed.append("swap \(c.phase) for \(c.now - c.unlockedSince)")
            try b.swap(s, verified: verified)
        }
        func relaunch() -> Bool { observed.append("relaunch"); return b.relaunch() }
        func checkReplaceable() throws {}
        func discard(_ s: UpdateInstaller.Staged, committed: Bool) -> UpdateInstaller.Cleanup { b.discard(s, committed: committed) }
        func clean() { UserDefaults(suiteName: suite)!.removePersistentDomain(forName: suite) }

        /// Starts a check (manual unless automatic installs are on) and holds it at the fetch (0),
        /// the download (1) or the final verification (2).
        func suspend(_ stage: Int) async -> Task<Void, Never> {
            b.holdFetch = stage == 0
            b.holdPrepare = stage == 1
            b.holdReverify = stage == 2
            if stage == 2 { c.wait(60) }  // an automatic install only reaches the final check when quiet
            let t = Task { await u.check(userInitiated: !auto) }
            for _ in 0..<10_000 {
                if b.fetchHold != nil || b.prepareHold != nil || b.reverifyHold != nil { return t }
                await Task.yield()
            }
            XCTFail("hold timeout")
            return t
        }

        func resume(_ t: Task<Void, Never>) async {
            b.holdFetch = false; b.holdPrepare = false; b.holdReverify = false
            b.resumeFetch(); b.resumePrepare(); b.resumeReverify()
            await t.value
        }
    }

    // MARK: The gate in every phase

    /// Automatic or manual; held at the check, the download or the final verification; and a lock
    /// asked for, engaged, or with the prompt up. Nothing goes in until a full minute unlocked.
    func testEveryInterruptionIsHeldUntilAFullMinuteUnlocked() async {
        var cases = 0
        for auto in [true, false] {
            for stage in 0...2 {
                for stop in 0...2 {
                    let r = Rig()
                    defer { r.clean() }
                    r.auto = auto
                    let t = await r.suspend(stage)
                    // 0: a lock asked for (the menu still closing); 1: locked; 2: the prompt is up.
                    r.c.ask()
                    r.p.dismissAll()
                    if stop > 0 { r.c.engage() }
                    if stop > 1 { r.c.escape() }
                    await r.resume(t)
                    let label = "auto \(auto) stage \(stage) stop \(stop)"
                    XCTAssertEqual(r.observed, [], label)
                    XCTAssertEqual(r.p.informed, [], label)
                    XCTAssertEqual(r.p.offers, auto || stage == 0 ? 0 : 1, label)
                    if stop == 0 { r.c.engage() }
                    r.c.unlock()
                    r.c.wait(59.999)
                    await r.u.tick()
                    XCTAssertEqual(r.observed, [], label)
                    r.c.wait(0.002)
                    await r.u.tick()
                    // A manual check held at the fetch never showed its offer, so there is no click.
                    XCTAssertEqual(r.b.relaunches, auto || stage != 0 ? 1 : 0, label)
                    XCTAssertEqual(r.b.commits, r.b.relaunches, label)
                    if r.b.commits == 1 { XCTAssertTrue(r.observed.first?.hasPrefix("swap unlocked for 60.00") == true, label) }
                    cases += 1
                }
            }
        }
        XCTAssertEqual(cases, 18)
    }

    // MARK: A lock and unlock during a manual install

    func testALockAndUnlockDuringAManualInstallWaitsTheFullMinute() async {
        for stage in [1, 2] {
            let r = Rig()
            defer { r.clean() }
            let t = await r.suspend(stage)
            XCTAssertEqual(r.p.offers, 1, "clicked Install in the offer")
            r.c.lock(); r.p.dismissAll(); r.c.unlock(); r.c.wait(0.1)
            await r.resume(t)
            XCTAssertEqual(r.observed, [], "stage \(stage): no swap 0.1 s after unlocking")
            XCTAssertTrue(r.u.approved, "the click is kept")
            r.c.wait(59.8)
            await r.u.tick()
            XCTAssertEqual(r.observed, [], "stage \(stage): 59.9 s")
            r.c.wait(0.2)
            await r.u.tick()
            XCTAssertEqual(r.b.commits, 1, "stage \(stage): after a full minute unlocked, with automatic installs off")
        }
    }

    /// A lock asked for that never started (it expired with the menu open) counts too.
    func testALockAskedForButNeverStartedCounts() async {
        let r = Rig()
        defer { r.clean() }
        let t = await r.suspend(1)
        r.c.ask()
        r.c.wait(3)
        XCTAssertEqual(r.c.phase, .unlocked)
        await r.resume(t)
        XCTAssertEqual(r.b.commits, 0)
        r.c.wait(60)
        await r.u.tick()
        XCTAssertEqual(r.b.commits, 1)
    }

    func testAFreshClickWhileUnlockedStillGoesStraightIn() async {
        let r = Rig()
        defer { r.clean() }
        r.c.lock(); r.c.unlock()  // an earlier lock, before the click
        await r.u.check(userInitiated: true)
        XCTAssertEqual(r.b.commits, 1, "no lock since the click: immediate")
        XCTAssertEqual(r.observed.first, "swap unlocked for 0.0", "unlocked, for 0 s")
    }

    func testAFreshClickAfterAHeldOneGoesStraightIn() async {
        let r = Rig()
        defer { r.clean() }
        let t = await r.suspend(1)
        r.c.lock(); r.p.dismissAll(); await r.resume(t)
        r.c.unlock()
        XCTAssertEqual(r.b.commits, 0)
        await r.u.installPending()  // the menu's Install, clicked now
        XCTAssertEqual(r.b.commits, 1)
    }

    // MARK: Not Now

    func testNotNowWithdrawsAnEarlierClick() async {
        let r = Rig()
        defer { r.clean() }
        let t = await r.suspend(1)
        r.c.lock(); await r.resume(t)
        XCTAssertTrue(r.u.approved)
        r.c.unlock(); r.c.wait(59)
        r.p.accepts = false
        await r.u.check(userInitiated: true)
        XCTAssertEqual(r.p.offers, 2)
        XCTAssertFalse(r.u.approved, "Not Now withdrew the click")
        XCTAssertNotNil(r.u.staged, "the copy stays for a fresh click")
        r.c.wait(1); await r.u.tick()
        r.c.wait(3600); await r.u.tick()
        XCTAssertEqual(r.b.relaunches, 0)
        await r.u.installPending()
        XCTAssertEqual(r.b.relaunches, 1, "a fresh click still works")
    }

    func testNotNowHoldsBackAnAutomaticInstallForADay() async {
        let r = Rig()
        defer { r.clean() }
        r.auto = true
        r.c.lock()
        await r.u.check(userInitiated: false)  // downloaded while locked
        r.c.unlock(); r.c.wait(30)
        r.p.accepts = false
        await r.u.check(userInitiated: true)   // Not Now at 30 s
        r.c.wait(60); await r.u.tick()
        XCTAssertEqual(r.b.commits, 0, "not reversed by the next tick")
        r.clock += 23 * 3600; r.c.wait(23 * 3600); await r.u.tick()
        XCTAssertEqual(r.b.commits, 0, "23 hours")
        r.clock += 3600; r.c.wait(3600); await r.u.tick()
        XCTAssertEqual(r.b.commits, 1, "a day later, automatic installs resume")
    }

    /// A window a lock closed isn't a Not Now: the earlier click stands.
    func testAWindowClosedByALockKeepsTheClick() async {
        let r = Rig()
        defer { r.clean() }
        let t = await r.suspend(1)
        r.c.lock(); await r.resume(t)
        r.c.unlock()
        r.p.holdOffer = true
        let check = Task { await r.u.check(userInitiated: true) }
        for _ in 0..<1000 where r.p.offerHold == nil { await Task.yield() }
        r.c.ask(); r.p.dismissAll(); r.c.engage()
        await check.value
        XCTAssertTrue(r.u.approved)
        r.c.unlock(); r.c.wait(60); await r.u.tick()
        XCTAssertEqual(r.b.commits, 1)
    }

    func testApprovalBelongsToTheVersionApproved() async {
        let r = Rig()
        defer { r.clean() }
        let t = await r.suspend(1)
        r.c.lock(); await r.resume(t)
        XCTAssertEqual(r.u.approval?.version, AppVersion("0.4.0"))
        r.b.publish("0.5.0")
        r.clock += 25 * 3600
        await r.u.tick()  // the due check replaces 0.4.0; automatic installs are off
        XCTAssertNil(r.u.staged)
        XCTAssertFalse(r.u.approved, "the click was for 0.4.0")
        r.c.unlock(); r.c.wait(60); await r.u.tick()
        XCTAssertEqual(r.b.commits, 0)
    }

    // MARK: Not Now lasts a day per version, across restarts

    func testNotNowSurvivesARestart() async {
        let r = Rig()
        defer { r.clean() }
        r.auto = true; r.p.accepts = false
        await r.u.check(userInitiated: true)  // Not Now to 0.4.0
        XCTAssertTrue(r.u.isDeclined(AppVersion("0.4.0")!))
        r.u.discardStaged()
        let next = r.restarted()
        XCTAssertTrue(next.isDeclined(AppVersion("0.4.0")!), "kept in the defaults")
        r.clock += 30; r.c.unlockedSince = r.c.now; r.c.wait(30)
        await next.check(userInitiated: false)  // the launch check downloads it
        r.clock += 30; r.c.wait(30); await next.tick()
        XCTAssertEqual(r.b.commits, 0, "a day's deferral, across the restart")
        XCTAssertTrue(next.statusText.hasSuffix("is ready to install"), next.statusText)
    }

    func testNotNowHoldsForEachVersionDeclined() async {
        let r = Rig()
        defer { r.clean() }
        r.auto = true; r.p.accepts = false
        await r.u.check(userInitiated: true)          // Not Now to 0.4.0
        r.b.publish("0.5.0"); await r.u.check(userInitiated: true)  // and to 0.5.0
        r.b.publish("0.4.0"); r.c.wait(120)
        await r.u.check(userInitiated: false)         // 0.5.0 withdrawn: 0.4.0 is the latest again
        XCTAssertEqual(r.b.commits, 0, "both deferrals kept")
        XCTAssertTrue(r.u.isDeclined(AppVersion("0.4.0")!) && r.u.isDeclined(AppVersion("0.5.0")!))
        XCTAssertFalse(r.u.isDeclined(AppVersion("0.6.0")!), "a version never declined")
    }

    func testAClickOverridesNotNowForThatVersion() async {
        let r = Rig()
        defer { r.clean() }
        r.auto = true; r.p.accepts = false
        await r.u.check(userInitiated: true)
        XCTAssertTrue(r.u.isDeclined(AppVersion("0.4.0")!))
        r.p.accepts = true
        await r.u.check(userInitiated: true)          // Install this time
        XCTAssertEqual(r.b.commits, 1)
        XCTAssertFalse(r.u.isDeclined(AppVersion("0.4.0")!))
    }

    /// A copy staged while locked, Not Now, then the feed changes. Just before a day nothing happens;
    /// at a day the check runs first, then whatever is current goes in.
    func testNotNowExpiresAtADayAndTheCheckComesFirst() async {
        for latest in ["0.3.0", "0.4.0", "0.5.0"] {
            let r = Rig()
            defer { r.clean() }
            r.auto = true; r.p.accepts = false
            r.c.lock(); await r.u.check(userInitiated: false)
            r.c.unlock(); r.c.wait(15)
            await r.u.check(userInitiated: true)      // Not Now
            r.b.publish(latest)
            r.c.wait(86_400); r.clock += 86_399.99
            await r.u.tick()
            XCTAssertEqual(r.b.commits, 0, latest)
            r.clock += 0.01; await r.u.tick()
            XCTAssertEqual(r.u.installed, latest == "0.3.0" ? nil : AppVersion(latest), latest)
        }
    }

    // MARK: A check that falls due during the final verification

    /// The daily check falls due while a waiting copy is being verified. The check runs first: the
    /// release was withdrawn, so nothing goes in. Both the automatic and the held path.
    func testACheckThatFallsDueDuringVerificationComesFirst() async {
        for held in [false, true] {
            let r = Rig()
            defer { r.clean() }
            r.auto = !held
            if held {
                let t = await r.suspend(1)          // click Install, then lock
                r.c.lock(); await r.resume(t)
            } else {
                r.c.lock(); await r.u.check(userInitiated: false)
            }
            XCTAssertNotNil(r.u.staged)
            r.c.unlock(); r.c.wait(60)
            r.clock += 86_399
            r.b.holdReverify = true
            let tick = Task { await r.u.tick() }
            for _ in 0..<1000 where r.b.reverifyHold == nil { await Task.yield() }
            r.b.publish("0.3.0")                    // withdrawn meanwhile
            r.clock += 2
            await r.u.tick()                         // busy: does nothing
            r.b.holdReverify = false
            r.b.resumeReverify()
            await tick.value
            let label = held ? "held" : "automatic"
            XCTAssertEqual(r.b.fetches, 2, "\(label): checked before the decision")
            XCTAssertEqual(r.b.commits, 0, "\(label): the withdrawn copy didn't go in")
            XCTAssertNil(r.u.staged, label)
        }
    }

    func testACheckThatFallsDueDuringVerificationThenInstallsTheSameVersion() async {
        let r = Rig()
        defer { r.clean() }
        r.auto = true
        r.c.lock(); await r.u.check(userInitiated: false)
        r.c.unlock(); r.c.wait(60)
        r.clock += 86_399
        r.b.holdReverify = true
        let tick = Task { await r.u.tick() }
        for _ in 0..<1000 where r.b.reverifyHold == nil { await Task.yield() }
        r.clock += 2
        r.b.holdReverify = false
        r.b.resumeReverify()
        await tick.value
        XCTAssertEqual(r.b.fetches, 2)
        XCTAssertEqual(r.b.commits, 1, "still the latest: installed after the check")
    }

    /// With automatic installs off: an offer, a failed check, a click on the shown version, then a
    /// lock during the final check. The click is held, and a held click waits for a check that
    /// succeeds, although the copy downloaded after the failure.
    func testAHeldClickAfterAFailedCheckWaitsForASuccessfulCheck() async {
        let r = Rig()
        defer { r.clean() }
        await r.u.check(userInitiated: false)        // finds 0.4.0, nothing downloaded
        XCTAssertNotNil(r.u.pending)
        r.b.fetchError = UpdateInstaller.Failure.download("down")
        r.clock += 24 * 3600
        await r.u.tick()                              // the daily check fails
        XCTAssertFalse(r.u.confirmed)
        r.b.holdReverify = true
        let click = Task { await r.u.installPending(shown: AppVersion("0.4.0")) }
        for _ in 0..<1000 where r.b.reverifyHold == nil { await Task.yield() }
        r.c.lock()
        r.b.holdReverify = false
        r.b.resumeReverify()
        await click.value
        XCTAssertNotNil(r.u.staged)
        XCTAssertTrue(r.u.approved)
        XCTAssertFalse(r.u.confirmed, "downloading isn't a successful check")
        r.c.unlock(); r.c.wait(60)
        await r.u.tick()
        XCTAssertEqual(r.b.commits, 0, "held, and the last check failed")
        r.b.fetchError = nil
        r.clock += 3600
        await r.u.tick()                              // the hourly retry succeeds
        XCTAssertEqual(r.b.commits, 1)
    }

    func testAnImmediateClickAfterAFailedCheckStillGoesIn() async {
        let r = Rig()
        defer { r.clean() }
        await r.u.check(userInitiated: false)
        r.b.fetchError = UpdateInstaller.Failure.download("down")
        r.clock += 24 * 3600
        await r.u.tick()
        await r.u.installPending(shown: AppVersion("0.4.0"))
        XCTAssertEqual(r.b.commits, 1, "the user's own click, unlocked throughout")
    }

    // MARK: Failures and quitting

    func testFailuresWhileLockedShowNothing() async {
        for step in [1, 2] {
            let r = Rig()
            defer { r.clean() }
            let t = await r.suspend(step)
            r.c.lock()
            r.b.prepareError = UpdateInstaller.Failure.checksumMismatch
            r.b.reverifyError = UpdateInstaller.Failure.untrustedApp("QA")
            await r.resume(t)
            XCTAssertTrue(r.p.informed.isEmpty)
            XCTAssertTrue(r.observed.isEmpty)
            XCTAssertNil(r.u.staged)
            XCTAssertFalse(r.u.approved)
        }
    }

    func testQuitDuringTheFinalCheckExchangesNothing() async {
        let r = Rig()
        defer { r.clean() }
        let t = await r.suspend(2)
        r.u.discardStaged()
        await r.resume(t)
        XCTAssertNil(r.u.staged)
        XCTAssertEqual(r.b.discards, [false])
        XCTAssertTrue(r.observed.isEmpty)
    }
}
