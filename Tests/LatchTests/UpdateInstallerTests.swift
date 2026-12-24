import Foundation
import LatchCore
import XCTest
@testable import Latch

/// Ported from Trading Clock with Latch's names. There is no Latch release yet, so the
/// end-to-end tests below are skipped until there is one.
///
/// The installer's refusals and its swap. The end-to-end tests need a real signed,
/// notarized release image, which isn't in the repository: put `Latch.dmg`
/// and `Latch.dmg.sha256` from any published release in `tmp/update-fixture/`
/// at the package root to run them. Without it they are skipped.
extension UpdateInstaller {
    /// Prepare, then commit straight away, as a manual install does.
    func install(_ release: ReleaseInfo, over installed: URL, current: AppVersion?) async throws -> AppVersion {
        let s = try await prepare(release, over: installed, current: current)
        do { try commit(s) } catch { UpdateInstaller.discard(s, committed: false); throw error }
        UpdateInstaller.discard(s, committed: true)
        return s.version
    }
}

final class UpdateInstallerTests: XCTestCase {
    private var dir: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        dir = fm.temporaryDirectory.appendingPathComponent("UpdateInstallerTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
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
        let installer = UpdateInstaller()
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

    // MARK: Swap

    /// An installer that accepts the ad-hoc test bundles, so commit's own re-check passes.
    private var lenient: UpdateInstaller {
        var i = UpdateInstaller()
        i.appRequirement = "identifier \"\(UpdateInstaller.bundleID)\""
        i.runsGatekeeper = false
        return i
    }

    private func stage(_ newVersion: String, over installed: URL) throws -> UpdateInstaller.Staged {
        let app = try makeApp(in: "staging", version: newVersion)
        return UpdateInstaller.Staged(version: AppVersion(newVersion)!, app: app, folder: app.deletingLastPathComponent(),
                                      installed: installed, current: AppVersion(version(of: installed) ?? ""))
    }

    func testCommitExchangesTheTwoCopiesThenDiscardsTheOld() throws {
        let installed = try makeApp(in: "installed", version: "0.3.0")
        let s = try stage("0.4.0", over: installed)
        try lenient.commit(s)
        XCTAssertEqual(version(of: installed), "0.4.0")
        XCTAssertEqual(version(of: s.app), "0.3.0", "the old copy sits in staging until the new one is confirmed")
        UpdateInstaller.discard(s, committed: true)
        XCTAssertFalse(fm.fileExists(atPath: s.folder.path))
        XCTAssertEqual(version(of: installed), "0.4.0")
    }

    /// QA: the two-rename fallback could lose the installed app and delete the only old
    /// copy. It's gone: without an atomic exchange, nothing moves.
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
            UpdateInstaller.discard(s, committed: false)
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

    func testOldCopyIsKeptWhenTheNewOneIsntConfirmedInPlace() throws {
        let installed = try makeApp(in: "installed", version: "0.3.0")
        let s = try stage("0.4.0", over: installed)
        var i = lenient
        i.exchange = { _, _ in 0 }  // "succeeds" without moving anything
        try i.commit(s)
        UpdateInstaller.discard(s, committed: true)
        XCTAssertTrue(fm.fileExists(atPath: s.app.path), "staging kept: the installed app isn't the new version")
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

    private func localRelease(image: URL, checksum: URL) throws -> ReleaseInfo {
        let json = """
        {"tag_name": "v9.0.0", "assets": [{"name": "Latch.dmg", "browser_download_url": "\(image.absoluteString)"},
         {"name": "Latch.dmg.sha256", "browser_download_url": "\(checksum.absoluteString)"}]}
        """
        return try UpdateFeed.parse(Data(json.utf8), allowFileAssets: true)
    }

    func testAnOversizedFeedIsCutOff() throws {
        let feed = dir.appendingPathComponent("latest.json")
        try Data(repeating: 0x20, count: UpdateLimits.feedBytes + 1).write(to: feed)
        XCTAssertThrowsError(try awaitResult { try await UpdateInstaller().fetchRelease(from: feed) }) {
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
        XCTAssertThrowsError(try awaitResult { try await UpdateInstaller().download(r1, into: out) }) {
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
        XCTAssertThrowsError(try awaitResult { try await UpdateInstaller().download(r2, into: out) }) {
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
        let app = try UpdateInstaller().extractApp(from: dmg, into: probe)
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
        let release = try awaitResult { try await UpdateInstaller().fetchRelease(from: feedFile) }
        return (release, real)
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

    func testInstallsAVerifiedReleaseOverTheOldCopy() throws {
        let (release, real) = try fixtureRelease()
        let installed = try makeApp(in: "Applications", version: "0.0.1")
        let installer = UpdateInstaller()
        let got = try awaitResult { try await installer.install(release, over: installed, current: AppVersion("0.0.1")) }
        XCTAssertEqual(got, real)
        XCTAssertEqual(version(of: installed), real.description)
        XCTAssertNil(UpdateInstaller.codeProblem(at: installed, requirement: UpdateInstaller.appRequirement(), nested: true))
        // Nothing left beside it.
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: installed.deletingLastPathComponent().path), [UpdateInstaller.appName])
    }

    func testRefusesAWrongChecksumAndKeepsTheOldCopy() throws {
        let (release, _) = try fixtureRelease(checksum: String(repeating: "0", count: 64))
        let installed = try makeApp(in: "Applications", version: "0.0.1")
        let installer = UpdateInstaller()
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
        let installer = UpdateInstaller()
        XCTAssertThrowsError(try awaitResult { try await installer.install(release, over: installed, current: AppVersion("0.0.1")) }) {
            guard case .untrustedDiskImage = $0 as? UpdateInstaller.Failure else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(version(of: installed), "0.0.1")
    }

    func testRefusesAnAppWhoseFilesWereChanged() throws {
        let dmg = fixture.appendingPathComponent("Latch.dmg")
        guard fm.fileExists(atPath: dmg.path) else { throw XCTSkip("no release image") }
        let app = try UpdateInstaller().extractApp(from: dmg, into: dir)
        let real = AppVersion(version(of: app) ?? "")!
        XCTAssertNoThrow(try UpdateInstaller().verify(app: app, announced: real, current: AppVersion("0.0.1")))
        // Change the bundled icon.
        let handle = try FileHandle(forWritingTo: app.appendingPathComponent("Contents/Resources/AppIcon.icns"))
        try handle.seekToEnd(); try handle.write(contentsOf: Data([0])); try handle.close()
        XCTAssertThrowsError(try UpdateInstaller().verify(app: app, announced: real, current: AppVersion("0.0.1"))) {
            guard case .untrustedApp = $0 as? UpdateInstaller.Failure else { return XCTFail("\($0)") }
        }
    }

    func testRefusesAnotherTeamsSignature() throws {
        let (release, _) = try fixtureRelease()
        let installed = try makeApp(in: "Applications", version: "0.0.1")
        var otherTeam = UpdateInstaller()
        otherTeam.appRequirement = UpdateInstaller.appRequirement(team: "ZZZZZZZZZZ")
        let installer = otherTeam
        XCTAssertThrowsError(try awaitResult { try await installer.install(release, over: installed, current: AppVersion("0.0.1")) }) {
            guard case .untrustedApp = $0 as? UpdateInstaller.Failure else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(version(of: installed), "0.0.1")
    }

    func testRefusesWhenTheAppIsntTheAnnouncedVersion() throws {
        let (release, real) = try fixtureRelease(tag: "v99.0.0")
        let installed = try makeApp(in: "Applications", version: "0.0.1")
        let installer = UpdateInstaller()
        XCTAssertThrowsError(try awaitResult { try await installer.install(release, over: installed, current: AppVersion("0.0.1")) }) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .versionMismatch(expected: "99.0.0", found: real.description))
        }
        XCTAssertEqual(version(of: installed), "0.0.1")
    }

    func testDoesNothingWhenNotNewer() throws {
        let (release, real) = try fixtureRelease()
        let installed = try makeApp(in: "Applications", version: real.description)
        let installer = UpdateInstaller()
        XCTAssertThrowsError(try awaitResult { try await installer.install(release, over: installed, current: real) }) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .notNewer(real.description))
        }
    }
}
