import LatchCore
import Foundation
import Security
import XCTest
@testable import Latch

/// The installer's refusals and its swap. The end-to-end tests need a real signed,
/// notarized release image, which isn't in the repository: put `Latch.dmg` and
/// `Latch.dmg.sha256` from any published release in `tmp/update-fixture/` at the
/// package root to run them. Without it they are skipped. Nothing here touches
/// /Applications: every "installed" copy is a bundle in a temporary folder.
/// The Trash is never the user's: every installer here moves "trashed" items into the
/// test's own `Trash` folder.
extension UpdateInstaller {
    /// Prepare, then commit straight away, as a manual install does.
    func install(_ release: ReleaseInfo, over installed: URL, current: AppVersion?) async throws -> AppVersion {
        guard let target = Target.capture(installed, version: current) else { throw Failure.notTheRunningCopy }
        let s = try await prepare(release, over: target, current: current)
        do { try commit(s) } catch { discard(s, committed: false); throw error }
        discard(s, committed: true)
        return s.version
    }
}

final class UpdateInstallerTests: XCTestCase {
    private var dir: URL!
    private let fm = FileManager.default
    /// Stands for the user's Trash.
    private var trashFolder: URL { dir.appendingPathComponent("Trash", isDirectory: true) }

    override func setUpWithError() throws {
        dir = fm.temporaryDirectory.appendingPathComponent("UpdateInstallerTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try fm.createDirectory(at: trashFolder, withIntermediateDirectories: true)
    }

    /// An installer whose Trash is `trashFolder`.
    private var testInstaller: UpdateInstaller {
        var i = UpdateInstaller()
        let bin = trashFolder
        i.trash = { url in
            let to = bin.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
            try FileManager.default.moveItem(at: url, to: to)
            return to
        }
        return i
    }

    /// What is in the stand-in Trash.
    private func trashed() throws -> [URL] {
        try fm.contentsOfDirectory(at: trashFolder, includingPropertiesForKeys: nil)
    }

    override func tearDownWithError() throws {
        // Undo the read-only test's permissions before removing.
        _ = UpdateInstaller.run("/bin/chmod", ["-R", "u+w", dir.path])
        try? fm.removeItem(at: dir)
    }

    // MARK: Helpers

    /// A minimal app bundle, ad-hoc signed, at `dir/<folder>/Latch.app`.
    private func makeApp(in folder: String, version: String, id: String = UpdateInstaller.bundleID, sign: Bool = true) throws -> URL {
        let app = dir.appendingPathComponent(folder).appendingPathComponent(UpdateInstaller.appName)
        let macos = app.appendingPathComponent("Contents/MacOS")
        try fm.createDirectory(at: macos, withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleIdentifier": id, "CFBundleShortVersionString": version,
                                    "CFBundleExecutable": "Latch", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        // Any Mach-O will do as the executable.
        try fm.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: macos.appendingPathComponent("Latch"))
        if sign {
            let r = UpdateInstaller.run("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
            XCTAssertEqual(r.status, 0, r.output)
        }
        return app
    }

    private func version(of app: URL) -> String? {
        (NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any])?["CFBundleShortVersionString"] as? String
    }

    /// Every file under `url` with its contents, to prove nothing changed.
    private func snapshot(_ url: URL) throws -> [String: Data] {
        var out: [String: Data] = [:]
        let e = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey])!
        for case let file as URL in e where (try file.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true {
            out[String(file.path.dropFirst(url.path.count))] = try Data(contentsOf: file)
        }
        return out
    }

    private func awaitResult<T>(_ body: @escaping @Sendable () async throws -> T) throws -> T {
        let done = expectation(description: "async")
        nonisolated(unsafe) var result: Result<T, Error>!
        Task {
            do { result = .success(try await body()) } catch { result = .failure(error) }
            done.fulfill()
        }
        wait(for: [done], timeout: 120)
        return try result.get()
    }

    private func localRelease(tag: String = "v9.0.0", image: URL, checksum: URL) throws -> ReleaseInfo {
        let json = """
        {"tag_name": "\(tag)", "assets": [{"name": "Latch.dmg", "browser_download_url": "\(image.absoluteString)"},
         {"name": "Latch.dmg.sha256", "browser_download_url": "\(checksum.absoluteString)"}]}
        """
        return try UpdateFeed.parse(Data(json.utf8), allowFileAssets: true)
    }

    // MARK: Before downloading

    func testRefusesWhatIsntAnAppBundle() {
        XCTAssertThrowsError(try UpdateInstaller.checkReplaceable(URL(fileURLWithPath: "/usr/local/bin/Latch"))) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .notAnAppBundle("/usr/local/bin/Latch"))
        }
    }

    func testRefusesATranslocatedCopy() {
        let p = URL(fileURLWithPath: "/private/var/folders/xy/AppTranslocation/1234/d/Latch.app")
        XCTAssertThrowsError(try UpdateInstaller.checkReplaceable(p)) { XCTAssertEqual($0 as? UpdateInstaller.Failure, .translocated) }
    }

    func testRefusesAFolderItCantWrite() throws {
        let app = try makeApp(in: "locked", version: "0.3.0")
        XCTAssertNoThrow(try UpdateInstaller.checkReplaceable(app))
        XCTAssertEqual(UpdateInstaller.run("/bin/chmod", ["a-w", app.deletingLastPathComponent().path]).status, 0)
        XCTAssertThrowsError(try UpdateInstaller.checkReplaceable(app)) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .notWritable(app.deletingLastPathComponent().path))
        }
    }

    // MARK: Checks

    func testChecksumMustMatch() throws {
        let file = dir.appendingPathComponent("x.dmg")
        try Data("hello\n".utf8).write(to: file)
        let good = "5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03"  // shasum -a 256 of "hello\n"
        XCTAssertNoThrow(try UpdateInstaller.verifyChecksum(of: file, expected: good))
        XCTAssertNoThrow(try UpdateInstaller.verifyChecksum(of: file, expected: good.uppercased()))
        XCTAssertThrowsError(try UpdateInstaller.verifyChecksum(of: file, expected: String(good.reversed()))) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .checksumMismatch)
        }
    }

    func testAdHocSignedAppIsRefused() throws {
        let app = try makeApp(in: "adhoc", version: "9.9.9")
        let installer = testInstaller
        XCTAssertThrowsError(try installer.verify(app: app, announced: AppVersion("9.9.9")!, current: AppVersion("0.3.0"))) {
            guard case .untrustedApp = $0 as? UpdateInstaller.Failure else { return XCTFail("\($0)") }
        }
        XCTAssertNotNil(UpdateInstaller.codeProblem(at: app, requirement: UpdateInstaller.appRequirement(), nested: true))
    }

    func testUnsignedAppIsRefused() throws {
        let app = try makeApp(in: "unsigned", version: "9.9.9", sign: false)
        XCTAssertNotNil(UpdateInstaller.codeProblem(at: app, requirement: UpdateInstaller.appRequirement(), nested: true))
    }

    func testRequirementsParse() {
        // A malformed requirement would make every check fail with "bad requirement".
        let app = URL(fileURLWithPath: "/System/Applications/Calculator.app")
        for req in [UpdateInstaller.appRequirement(), UpdateInstaller.diskImageRequirement()] {
            let problem = UpdateInstaller.codeProblem(at: app, requirement: req, nested: false) ?? ""
            XCTAssertFalse(problem.hasPrefix("bad requirement"), problem)
        }
        // And Apple's own app is not ours.
        XCTAssertNotNil(UpdateInstaller.codeProblem(at: app, requirement: UpdateInstaller.appRequirement(), nested: false))
    }

    func testTheIdentityIsLatch() {
        XCTAssertEqual(UpdateInstaller.bundleID, "com.laldinsoft.latch")
        XCTAssertEqual(UpdateInstaller.appName, "Latch.app")
        XCTAssertEqual(UpdateInstaller.teamID, "A8F2K75G7M")
        let plist = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/Info.plist")
        let info = NSDictionary(contentsOf: plist) as? [String: Any]
        XCTAssertEqual(info?["CFBundleIdentifier"] as? String, UpdateInstaller.bundleID, "the updater checks the id the app ships with")
    }

    // MARK: A refused download leaves the installed app untouched

    func testAWrongChecksumLeavesTheInstalledAppUntouched() throws {
        let installed = try makeApp(in: "Applications", version: "0.3.0")
        let before = try snapshot(installed)
        let image = dir.appendingPathComponent("served/Latch.dmg")
        try fm.createDirectory(at: image.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not the release".utf8).write(to: image)
        let sum = dir.appendingPathComponent("served/Latch.dmg.sha256")
        try Data((String(repeating: "0", count: 64) + "  Latch.dmg\n").utf8).write(to: sum)
        let release = try localRelease(image: image, checksum: sum)
        XCTAssertThrowsError(try awaitResult { [i = testInstaller] in try await i.install(release, over: installed, current: AppVersion("0.3.0")) }) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .checksumMismatch)
        }
        XCTAssertEqual(try snapshot(installed), before)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: installed.deletingLastPathComponent().path), [UpdateInstaller.appName],
                       "nothing left beside it")
    }

    func testAnUnsignedImageWithAMatchingChecksumLeavesTheInstalledAppUntouched() throws {
        let installed = try makeApp(in: "Applications", version: "0.3.0")
        let before = try snapshot(installed)
        let image = dir.appendingPathComponent("served/Latch.dmg")
        try fm.createDirectory(at: image.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not a disk image at all".utf8).write(to: image)
        let hex = try XCTUnwrap(UpdateFeed.parseChecksum(UpdateInstaller.run("/usr/bin/shasum", ["-a", "256", image.path]).output))
        let sum = dir.appendingPathComponent("served/Latch.dmg.sha256")
        try Data("\(hex)  Latch.dmg\n".utf8).write(to: sum)
        let release = try localRelease(image: image, checksum: sum)
        XCTAssertThrowsError(try awaitResult { [i = testInstaller] in try await i.install(release, over: installed, current: AppVersion("0.3.0")) }) {
            guard case .untrustedDiskImage = $0 as? UpdateInstaller.Failure else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(try snapshot(installed), before)
    }

    func testAMissingDownloadLeavesTheInstalledAppUntouched() throws {
        let installed = try makeApp(in: "Applications", version: "0.3.0")
        let before = try snapshot(installed)
        let release = try localRelease(image: dir.appendingPathComponent("gone/Latch.dmg"),
                                       checksum: dir.appendingPathComponent("gone/Latch.dmg.sha256"))
        XCTAssertThrowsError(try awaitResult { [i = testInstaller] in try await i.install(release, over: installed, current: AppVersion("0.3.0")) }) {
            guard case .download = $0 as? UpdateInstaller.Failure else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(try snapshot(installed), before)
    }

    // MARK: Swap

    /// An installer that accepts the ad-hoc test bundles, so commit's own re-check passes.
    private var lenient: UpdateInstaller {
        var i = testInstaller
        i.appRequirement = "identifier \"\(UpdateInstaller.bundleID)\""
        i.runsGatekeeper = false
        return i
    }

    private func stage(_ newVersion: String, over installed: URL, folder: String = "staging") throws -> UpdateInstaller.Staged {
        let app = try makeApp(in: folder, version: newVersion)
        let current = AppVersion(version(of: installed) ?? "")
        return UpdateInstaller.Staged(version: AppVersion(newVersion)!, app: app, folder: app.deletingLastPathComponent(),
                                      target: try XCTUnwrap(UpdateInstaller.Target.capture(installed, version: current)),
                                      current: current)
    }

    // MARK: Only the running copy is replaced (QA round 1, P1; round 3 design)

    /// QA's probe: while 0.4.0 waits, the running 0.3.0 is moved aside and another bundle (a
    /// newer Latch, or another app) is put at its path. The update refuses, both bundles stay
    /// exactly as they are, and nothing is deleted.
    func testAReplacedCopyAtThePathIsRefusedAndKept() throws {
        for newer in [true, false] {
            let installed = try makeApp(in: "old-\(newer)", version: "0.3.0")
            let s = try stage("0.4.0", over: installed, folder: "staging-\(newer)")
            let fresh = try makeApp(in: "fresh-\(newer)", version: "0.5.0", id: newer ? UpdateInstaller.bundleID : "qa.other")
            let moved = dir.appendingPathComponent("moved-\(newer).app")
            try fm.moveItem(at: installed, to: moved)
            try fm.moveItem(at: fresh, to: installed)
            let before = try snapshot(installed), movedBefore = try snapshot(moved)
            XCTAssertThrowsError(try lenient.commit(s)) {
                if newer {
                    XCTAssertEqual($0 as? UpdateInstaller.Failure, .newerInPlace("0.5.0"))
                } else {
                    XCTAssertEqual($0 as? UpdateInstaller.Failure, .targetChanged(installed.path))
                }
            }
            XCTAssertEqual(testInstaller.discard(s, committed: false), .removed)
            XCTAssertEqual(try snapshot(installed), before, "the bundle now at the path is untouched")
            XCTAssertEqual(try snapshot(moved), movedBefore, "the moved original is untouched")
            XCTAssertFalse(fm.fileExists(atPath: s.folder.path), "only our own staging was removed")
        }
    }

    func testAMovedCopyIsRefused() throws {
        let installed = try makeApp(in: "moved", version: "0.3.0")
        let s = try stage("0.4.0", over: installed, folder: "staging-moved")
        try fm.moveItem(at: installed, to: dir.appendingPathComponent("elsewhere.app"))
        XCTAssertThrowsError(try lenient.commit(s)) { XCTAssertEqual($0 as? UpdateInstaller.Failure, .targetChanged(installed.path)) }
        XCTAssertFalse(fm.fileExists(atPath: installed.path), "nothing was put there either")
    }

    func testCaptureNeedsOurIDAndTheRunningVersion() throws {
        let app = try makeApp(in: "capture", version: "0.3.0")
        XCTAssertNotNil(UpdateInstaller.Target.capture(app, version: AppVersion("0.3.0")))
        XCTAssertNotNil(UpdateInstaller.Target.capture(app, version: AppVersion("0.3")), "the same version, written short")
        XCTAssertNil(UpdateInstaller.Target.capture(app, version: AppVersion("0.2.0")), "not the version running")
        XCTAssertNil(UpdateInstaller.Target.capture(app, version: nil))
        let other = try makeApp(in: "other", version: "0.3.0", id: "qa.other")
        XCTAssertNil(UpdateInstaller.Target.capture(other, version: AppVersion("0.3.0")), "another app")
        XCTAssertNil(UpdateInstaller.Target.capture(dir.appendingPathComponent("none.app"), version: AppVersion("0.3.0")))
    }

    /// QA round 2's P1 probe, under the new design. A file is made unreadable before launch and
    /// another added after it: the cheap check doesn't look at contents, so the exchange goes
    /// ahead, but the changed old copy goes to the Trash whole, the added file included. Nothing
    /// is deleted.
    func testAChangedOldCopyGoesToTheTrashWhole() throws {
        let old = try makeApp(in: "old", version: "0.3.0")
        let unreadable = old.appendingPathComponent("Contents/unreadable")
        try Data([1]).write(to: unreadable)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: unreadable.path)
        let s = try stage("0.4.0", over: old)
        try Data([2]).write(to: old.appendingPathComponent("Contents/changed"))
        try lenient.commit(s)
        XCTAssertEqual(version(of: old), "0.4.0")
        guard case .trashed(let where_?) = lenient.discard(s, committed: true) else { return XCTFail("not trashed") }
        XCTAssertEqual(version(of: where_), "0.3.0")
        XCTAssertTrue(fm.fileExists(atPath: where_.appendingPathComponent("Contents/changed").path), "the change survives, in the Trash")
        XCTAssertFalse(fm.fileExists(atPath: s.folder.path), "the emptied staging folder is gone")
    }

    /// If the Trash refuses, the old copy stays where it came out and `.left` says where.
    func testWhenTheTrashRefusesTheOldCopyStaysAndSaysWhere() throws {
        let installed = try makeApp(in: "installed", version: "0.3.0")
        let s = try stage("0.4.0", over: installed)
        var i = lenient
        struct NoTrash: Error {}
        i.trash = { _ in throw NoTrash() }
        try i.commit(s)
        guard case .left(let url, _) = i.discard(s, committed: true) else { return XCTFail("said it was clean") }
        XCTAssertEqual(url, s.app)
        XCTAssertEqual(version(of: s.app), "0.3.0", "still there")
    }

    /// QA round 3: after the exchange the staging folder can't be searched, so there's no
    /// telling whether the old copy is in it. It is reported as left, at its path, and the
    /// Trash isn't tried; once access is back it is there, intact.
    func testAnOldCopyThatCantBeLookedUpIsReportedAsLeft() throws {
        let installed = try makeApp(in: "installed", version: "0.3.0")
        let s = try stage("0.4.0", over: installed, folder: "staging-unsearchable")
        try lenient.commit(s)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: s.folder.path)
        let result = lenient.discard(s, committed: true)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: s.folder.path)
        guard case .left(let url, _) = result else { return XCTFail("called clean: \(result)") }
        XCTAssertEqual(url, s.app)
        XCTAssertEqual(version(of: s.app), "0.3.0", "the old copy is there")
        XCTAssertEqual(try trashed(), [])
        XCTAssertTrue(Updater.mayExist(s.app.path))
    }

    /// Staging that never went in is our own private folder and goes whole, whatever is in it
    /// (QA round 2 cases 0–3 and 5). A removal that fails says so (case 4).
    func testStagingThatNeverWentInIsRemovedWholeOrReported() throws {
        let installed = try makeApp(in: "installed", version: "0.3.0")
        let s = try stage("0.4.0", over: installed, folder: "staging-odd")
        try Data([1]).write(to: s.folder.appendingPathComponent("extra"))
        XCTAssertEqual(testInstaller.discard(s, committed: false), .removed)
        XCTAssertFalse(fm.fileExists(atPath: s.folder.path))

        let t = try stage("0.4.0", over: installed, folder: "staging-locked")
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: t.folder.path)
        guard case .left(let url, _) = testInstaller.discard(t, committed: false) else { return XCTFail("said it was removed") }
        XCTAssertEqual(url, t.folder)
        XCTAssertTrue(fm.fileExists(atPath: t.folder.path))
    }

    /// If another bundle takes the target's place after the last check (between the check and
    /// the exchange), whatever comes out of the exchange goes to the Trash: it is never deleted.
    func testWhatComesOutOfTheExchangeGoesToTheTrash() throws {
        let installed = try makeApp(in: "race", version: "0.3.0")
        let s = try stage("0.4.0", over: installed, folder: "staging-race")
        let intruder = try makeApp(in: "intruder", version: "0.3.0", id: "qa.other")
        var i = lenient
        let path = installed.path, intruderPath = intruder.path, aside = dir.appendingPathComponent("aside.app").path
        i.exchange = { a, b in
            // The race: the target goes, another bundle arrives, then the exchange runs.
            _ = rename(path, aside)
            _ = rename(intruderPath, path)
            return renamex_np(a, b, UInt32(RENAME_SWAP)) == 0 ? 0 : errno
        }
        try i.commit(s)
        XCTAssertEqual(version(of: installed), "0.4.0")
        guard case .trashed(let where_?) = i.discard(s, committed: true) else { return XCTFail("not trashed") }
        XCTAssertEqual((NSDictionary(contentsOf: where_.appendingPathComponent("Contents/Info.plist")) as? [String: Any])?["CFBundleIdentifier"] as? String,
                       "qa.other", "the displaced bundle is in the Trash, not deleted")
        XCTAssertEqual(version(of: dir.appendingPathComponent("aside.app")), "0.3.0", "the original, moved aside, is untouched")
    }

    /// QA round 3 blocker: the exchange takes only the staged folder that was verified. The
    /// same folder goes in; a different folder at the staging path (here an empty one) is
    /// refused before the exchange, which is never called.
    func testTheExchangeTakesOnlyTheFolderThatWasVerified() throws {
        final class Calls: @unchecked Sendable { var count = 0 }
        for different in [false, true] {
            let installed = try makeApp(in: "installed-\(different)", version: "0.3.0")
            let s = try stage("0.4.0", over: installed, folder: "staging-\(different)")
            var i = lenient
            let calls = Calls()
            i.exchange = { _, _ in calls.count += 1; return ENOTSUP }  // records, moves nothing
            let verified = try i.reverify(s)
            if different {
                try fm.moveItem(at: s.app, to: s.folder.appendingPathComponent("verified-aside.app"))
                try fm.createDirectory(at: s.app, withIntermediateDirectories: false)
            }
            XCTAssertThrowsError(try i.swap(s, verified: verified)) {
                if different {
                    XCTAssertEqual($0 as? UpdateInstaller.Failure, .untrustedApp("the staged copy changed"))
                } else {
                    XCTAssertEqual($0 as? UpdateInstaller.Failure, .swapUnsupported(installed.deletingLastPathComponent().path))
                }
            }
            XCTAssertEqual(calls.count, different ? 0 : 1, different ? "no exchange for another folder" : "the verified folder reaches the exchange")
            XCTAssertEqual(version(of: installed), "0.3.0")
        }
        // And a missing staged folder.
        let installed = try makeApp(in: "installed-gone", version: "0.3.0")
        let s = try stage("0.4.0", over: installed, folder: "staging-gone")
        let verified = try lenient.reverify(s)
        try fm.removeItem(at: s.app)
        XCTAssertThrowsError(try lenient.swap(s, verified: verified))
    }

    func testTheRunningCopyIsOnlyTakenWhenItMatchesTheProcess() {
        // The test runner is no app bundle with our id, so there is no target, and a backend
        // without one refuses before downloading.
        XCTAssertNil(UpdateInstaller.Target.running())
        XCTAssertThrowsError(try UpdateInstaller.checkTarget(nil)) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .notTheRunningCopy)
        }
    }

    func testCommitExchangesTheTwoCopiesThenTrashesTheOld() throws {
        let installed = try makeApp(in: "installed", version: "0.3.0")
        let s = try stage("0.4.0", over: installed)
        try lenient.commit(s)
        XCTAssertEqual(version(of: installed), "0.4.0")
        XCTAssertEqual(version(of: s.app), "0.3.0", "the old copy came out into staging")
        guard case .trashed = lenient.discard(s, committed: true) else { return XCTFail("not trashed") }
        XCTAssertFalse(fm.fileExists(atPath: s.folder.path))
        XCTAssertEqual(try trashed().map { version(of: $0) }, ["0.3.0"])
        XCTAssertEqual(version(of: installed), "0.4.0")
    }

    /// Without an atomic exchange, nothing moves.
    func testAVolumeWithoutAtomicSwapIsRefusedAndNothingMoves() throws {
        for code in [ENOTSUP, EINVAL] {
            let installed = try makeApp(in: "installed-\(code)", version: "0.3.0")
            let s = try stage("0.4.0", over: installed)
            var i = lenient
            i.exchange = { _, _ in code }
            XCTAssertThrowsError(try i.commit(s)) {
                XCTAssertEqual($0 as? UpdateInstaller.Failure, .swapUnsupported(installed.deletingLastPathComponent().path))
            }
            XCTAssertEqual(version(of: installed), "0.3.0")
            XCTAssertEqual(version(of: s.app), "0.4.0")
            XCTAssertEqual(i.discard(s, committed: false), .removed)
            XCTAssertEqual(version(of: installed), "0.3.0", "discarding staging never touches the installed app")
            XCTAssertFalse(fm.fileExists(atPath: s.folder.path))
        }
    }

    func testAFailedSwapLeavesTheInstalledCopy() throws {
        let installed = try makeApp(in: "installed", version: "0.3.0")
        let s = try stage("0.4.0", over: installed)
        var i = lenient
        i.exchange = { _, _ in EACCES }
        XCTAssertThrowsError(try i.commit(s)) {
            guard case .replaceFailed = $0 as? UpdateInstaller.Failure else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(version(of: installed), "0.3.0")
    }

    /// An exchange that "succeeds" without moving anything: what is in staging goes to the
    /// Trash (here the new copy), and the installed app is untouched. Nothing is deleted.
    func testAnExchangeThatMovedNothingStillDeletesNothing() throws {
        let installed = try makeApp(in: "installed", version: "0.3.0")
        let s = try stage("0.4.0", over: installed)
        var i = lenient
        i.exchange = { _, _ in 0 }
        try i.commit(s)
        guard case .trashed = i.discard(s, committed: true) else { return XCTFail("not trashed") }
        XCTAssertEqual(version(of: installed), "0.3.0")
        XCTAssertEqual(try trashed().map { version(of: $0) }, ["0.4.0"])
    }

    func testCommitChecksTheStagedAppAgain() throws {
        let installed = try makeApp(in: "installed", version: "0.3.0")
        let s = try stage("0.4.0", over: installed)
        // Changed after it was verified: the plist now says another version.
        let plist = s.app.appendingPathComponent("Contents/Info.plist")
        let d = NSMutableDictionary(contentsOf: plist)!
        d["CFBundleShortVersionString"] = "0.4.1"
        d.write(to: plist, atomically: true)
        XCTAssertThrowsError(try lenient.commit(s))
        XCTAssertEqual(version(of: installed), "0.3.0")
    }

    // MARK: Size caps

    func testAnOversizedFeedIsCutOff() throws {
        let feed = dir.appendingPathComponent("latest.json")
        try Data(repeating: 0x20, count: UpdateLimits.feedBytes + 1).write(to: feed)
        XCTAssertThrowsError(try awaitResult { [i = testInstaller] in try await i.fetchRelease(from: feed) }) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .tooLarge("latest.json"))
        }
    }

    func testAnOversizedChecksumOrImageIsCutOffAndRemoved() throws {
        let small = dir.appendingPathComponent("small.dmg")
        try Data("x".utf8).write(to: small)
        let bigSum = dir.appendingPathComponent("big.sha256")
        try Data(repeating: 0x61, count: UpdateLimits.checksumBytes + 1).write(to: bigSum)
        let out = dir.appendingPathComponent("out", isDirectory: true)
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        let r1 = try localRelease(image: small, checksum: bigSum)
        XCTAssertThrowsError(try awaitResult { [i = testInstaller] in try await i.download(r1, into: out) }) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .tooLarge("big.sha256"))
        }

        // An image one byte over the cap, whatever the feed declares.
        let big = dir.appendingPathComponent("big.dmg")
        fm.createFile(atPath: big.path, contents: nil)
        let h = try FileHandle(forWritingTo: big)
        try h.truncate(atOffset: UInt64(UpdateLimits.diskImageBytes + 1)); try h.close()
        let sum = dir.appendingPathComponent("ok.sha256")
        try Data((String(repeating: "0", count: 64) + "  Latch.dmg\n").utf8).write(to: sum)
        let r2 = try localRelease(image: big, checksum: sum)
        XCTAssertThrowsError(try awaitResult { [i = testInstaller] in try await i.download(r2, into: out) }) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .tooLarge("big.dmg"))
        }
        XCTAssertFalse(fm.fileExists(atPath: out.appendingPathComponent(ReleaseInfo.diskImageName).path), "partial image removed")
    }

    func testOnlyHTTPSAndAllowedFileAddresses() {
        XCTAssertTrue(UpdateInstaller.allowed(URL(string: "https://github.com/x")!, files: false))
        XCTAssertFalse(UpdateInstaller.allowed(URL(string: "http://github.com/x")!, files: true))
        XCTAssertFalse(UpdateInstaller.allowed(URL(string: "file:///tmp/x")!, files: false))
        XCTAssertTrue(UpdateInstaller.allowed(URL(string: "file:///tmp/x")!, files: true))
        XCTAssertFalse(UpdateInstaller.allowed(URL(string: "https:///nohost")!, files: false))
    }

    // MARK: Relaunch

    func testRelauncherWaitsForTheOldProcessThenOpens() throws {
        // A stand-in for the running app, and `touch` standing in for `open`.
        let old = Process()
        old.executableURL = URL(fileURLWithPath: "/bin/sleep")
        old.arguments = ["1.5"]
        try old.run()
        let marker = dir.appendingPathComponent("Latch \"quoted\" $HOME.app")
        let relauncher = try Updater.startRelauncher(waitingFor: old.processIdentifier, open: marker, opener: "/usr/bin/touch")
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertTrue(old.isRunning)
        XCTAssertFalse(fm.fileExists(atPath: marker.path), "opened before the old copy quit")
        relauncher.waitUntilExit()
        XCTAssertFalse(old.isRunning)
        XCTAssertTrue(fm.fileExists(atPath: marker.path), "the path reaches the opener unchanged")
    }

    // MARK: End to end, with a real release image

    private var fixture: URL {
        // Tests/LatchTests/<this file> → package root.
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("tmp/update-fixture", isDirectory: true)
    }

    /// The fixture's app version, read by extracting it once.
    private func fixtureRelease(tag: String? = nil, checksum: String? = nil, image: URL? = nil) throws -> (ReleaseInfo, AppVersion) {
        let dmg = fixture.appendingPathComponent("Latch.dmg")
        guard fm.fileExists(atPath: dmg.path) else { throw XCTSkip("no release image in \(fixture.path)") }
        let probe = dir.appendingPathComponent("probe", isDirectory: true)
        try fm.createDirectory(at: probe, withIntermediateDirectories: true)
        let app = try testInstaller.extractApp(from: dmg, into: probe)
        let real = AppVersion(version(of: app) ?? "")!
        try fm.removeItem(at: probe)

        let feedDir = dir.appendingPathComponent("feed", isDirectory: true)
        try fm.createDirectory(at: feedDir, withIntermediateDirectories: true)
        let sum = feedDir.appendingPathComponent("Latch.dmg.sha256")
        if let checksum { try Data("\(checksum)  Latch.dmg\n".utf8).write(to: sum) } else {
            try fm.copyItem(at: fixture.appendingPathComponent("Latch.dmg.sha256"), to: sum)
        }
        let t = tag ?? "v\(real)"
        let json = """
        {"tag_name": "\(t)", "draft": false, "prerelease": false, "html_url": "https://example.invalid/\(t)",
         "assets": [{"name": "Latch.dmg", "browser_download_url": "\((image ?? dmg).absoluteString)"},
                    {"name": "Latch.dmg.sha256", "browser_download_url": "\(sum.absoluteString)"}]}
        """
        let feedFile = feedDir.appendingPathComponent("latest.json")
        try Data(json.utf8).write(to: feedFile)
        let release = try awaitResult { [i = testInstaller] in try await i.fetchRelease(from: feedFile) }
        return (release, real)
    }

    func testInstallsAVerifiedReleaseOverTheOldCopy() throws {
        let (release, real) = try fixtureRelease()
        let installed = try makeApp(in: "Applications", version: "0.0.1")
        let installer = testInstaller
        let got = try awaitResult { try await installer.install(release, over: installed, current: AppVersion("0.0.1")) }
        XCTAssertEqual(got, real)
        XCTAssertEqual(version(of: installed), real.description)
        XCTAssertNil(UpdateInstaller.codeProblem(at: installed, requirement: UpdateInstaller.appRequirement(), nested: true))
        // Nothing left beside it.
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: installed.deletingLastPathComponent().path), [UpdateInstaller.appName])
    }

    /// Accessibility access is granted to the app's designated requirement: its bundle id and
    /// its Developer ID team. The published app's requirement is exactly that, and the updater
    /// demands it (plus notarization) of anything it installs, so a replaced copy meets the
    /// requirement macOS recorded for the old one.
    func testTheReleasedAppsDesignatedRequirementIsWhatTheUpdaterDemands() throws {
        let dmg = fixture.appendingPathComponent("Latch.dmg")
        guard fm.fileExists(atPath: dmg.path) else { throw XCTSkip("no release image") }
        let app = try testInstaller.extractApp(from: dmg, into: dir)
        var code: SecStaticCode?
        XCTAssertEqual(SecStaticCodeCreateWithPath(app as CFURL, [], &code), errSecSuccess)
        var requirement: SecRequirement?
        XCTAssertEqual(SecCodeCopyDesignatedRequirement(try XCTUnwrap(code), [], &requirement), errSecSuccess)
        var text: CFString?
        XCTAssertEqual(SecRequirementCopyString(try XCTUnwrap(requirement), [], &text), errSecSuccess)
        let designated = (text as String?) ?? ""
        XCTAssertEqual(designated, "identifier \"com.laldinsoft.latch\" and anchor apple generic"
                       + " and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */"
                       + " and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */"
                       + " and certificate leaf[subject.OU] = A8F2K75G7M")
        XCTAssertEqual(UpdateInstaller.appRequirement(), "identifier \"com.laldinsoft.latch\" and anchor apple generic"
                       + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
                       + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
                       + " and certificate leaf[subject.OU] = \"A8F2K75G7M\" and notarized",
                       "the designated requirement, and notarized")
        XCTAssertNil(UpdateInstaller.codeProblem(at: app, requirement: designated, nested: true))
    }

    func testRefusesAWrongChecksumAndKeepsTheOldCopy() throws {
        let (release, _) = try fixtureRelease(checksum: String(repeating: "0", count: 64))
        let installed = try makeApp(in: "Applications", version: "0.0.1")
        let installer = testInstaller
        XCTAssertThrowsError(try awaitResult { try await installer.install(release, over: installed, current: AppVersion("0.0.1")) }) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .checksumMismatch)
        }
        XCTAssertEqual(version(of: installed), "0.0.1")
    }

    func testRefusesATamperedImageEvenWithAMatchingChecksum() throws {
        // Flip one byte in the middle of the image, and publish the tampered file's own hash.
        let original = fixture.appendingPathComponent("Latch.dmg")
        guard fm.fileExists(atPath: original.path) else { throw XCTSkip("no release image") }
        var bytes = try Data(contentsOf: original)
        bytes[bytes.count / 2] ^= 0xFF
        let tampered = dir.appendingPathComponent("tampered.dmg")
        try bytes.write(to: tampered)
        let sum = UpdateInstaller.run("/usr/bin/shasum", ["-a", "256", tampered.path]).output
        let (release, _) = try fixtureRelease(checksum: UpdateFeed.parseChecksum(sum), image: tampered)
        let installed = try makeApp(in: "Applications", version: "0.0.1")
        let before = try snapshot(installed)
        let installer = testInstaller
        XCTAssertThrowsError(try awaitResult { try await installer.install(release, over: installed, current: AppVersion("0.0.1")) }) {
            guard case .untrustedDiskImage = $0 as? UpdateInstaller.Failure else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(try snapshot(installed), before)
    }

    func testRefusesAnAppWhoseFilesWereChanged() throws {
        let dmg = fixture.appendingPathComponent("Latch.dmg")
        guard fm.fileExists(atPath: dmg.path) else { throw XCTSkip("no release image") }
        let app = try testInstaller.extractApp(from: dmg, into: dir)
        let real = AppVersion(version(of: app) ?? "")!
        XCTAssertNoThrow(try testInstaller.verify(app: app, announced: real, current: AppVersion("0.0.1")))
        // Change the bundled icon by one byte.
        let handle = try FileHandle(forWritingTo: app.appendingPathComponent("Contents/Resources/AppIcon.icns"))
        try handle.seekToEnd(); try handle.write(contentsOf: Data([0])); try handle.close()
        XCTAssertThrowsError(try testInstaller.verify(app: app, announced: real, current: AppVersion("0.0.1"))) {
            guard case .untrustedApp = $0 as? UpdateInstaller.Failure else { return XCTFail("\($0)") }
        }
    }

    func testRefusesAnotherTeamsSignature() throws {
        let (release, _) = try fixtureRelease()
        let installed = try makeApp(in: "Applications", version: "0.0.1")
        var otherTeam = testInstaller
        otherTeam.appRequirement = UpdateInstaller.appRequirement(team: "ZZZZZZZZZZ")
        let installer = otherTeam
        XCTAssertThrowsError(try awaitResult { try await installer.install(release, over: installed, current: AppVersion("0.0.1")) }) {
            guard case .untrustedApp = $0 as? UpdateInstaller.Failure else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(version(of: installed), "0.0.1")
    }

    func testRefusesAnotherBundleID() throws {
        let (release, _) = try fixtureRelease()
        let installed = try makeApp(in: "Applications", version: "0.0.1")
        var otherApp = testInstaller
        otherApp.appRequirement = UpdateInstaller.appRequirement(bundleID: "com.laldinsoft.trading-clock")
        let installer = otherApp
        XCTAssertThrowsError(try awaitResult { try await installer.install(release, over: installed, current: AppVersion("0.0.1")) }) {
            guard case .untrustedApp = $0 as? UpdateInstaller.Failure else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(version(of: installed), "0.0.1")
    }

    func testRefusesWhenTheAppIsntTheAnnouncedVersion() throws {
        let (release, real) = try fixtureRelease(tag: "v99.0.0")
        let installed = try makeApp(in: "Applications", version: "0.0.1")
        let installer = testInstaller
        XCTAssertThrowsError(try awaitResult { try await installer.install(release, over: installed, current: AppVersion("0.0.1")) }) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .versionMismatch(expected: "99.0.0", found: real.description))
        }
        XCTAssertEqual(version(of: installed), "0.0.1")
    }

    func testDoesNothingWhenNotNewer() throws {
        let (release, real) = try fixtureRelease()
        let installed = try makeApp(in: "Applications", version: real.description)
        let installer = testInstaller
        XCTAssertThrowsError(try awaitResult { try await installer.install(release, over: installed, current: real) }) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .notNewer(real.description))
        }
    }
}
