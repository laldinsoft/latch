import Foundation
import XCTest
@testable import LatchCore

final class UpdateFeedTests: XCTestCase {
    private func v(_ s: String) -> AppVersion { AppVersion(s)! }

    // MARK: Versions

    func testParsesPlainAndTaggedVersions() {
        XCTAssertEqual(v("0.3.0").parts, [0, 3, 0])
        XCTAssertEqual(v("v0.4.1").parts, [0, 4, 1])
        XCTAssertEqual(v("1.2").parts, [1, 2, 0])
        XCTAssertEqual(v(" 2 ").parts, [2, 0, 0])
        XCTAssertEqual(v("v0.4.0").description, "0.4.0")
    }

    func testRejectsAnythingButNumbers() {
        for bad in ["", "v", "1.0.0-beta", "1..0", "1.0.", "a.b.c", "1.2.3.4.5", "١.٢.٣", "+1.0"] {
            XCTAssertNil(AppVersion(bad), bad)
        }
    }

    func testOrdersNumericallyNotAlphabetically() {
        XCTAssertLessThan(v("0.3.0"), v("0.4.0"))
        XCTAssertLessThan(v("0.9.0"), v("0.10.0"))
        XCTAssertLessThan(v("0.3.9"), v("1.0"))
        XCTAssertLessThan(v("1.0"), v("1.0.1"))
        XCTAssertEqual(v("1.0"), v("1.0.0"))
        XCTAssertFalse(v("0.4.0") > v("0.4.0"))
        XCTAssertFalse(v("0.3.0") > v("0.4.0"))
    }

    // MARK: Feed

    private func feed(tag: String = "v0.4.0", draft: Bool = false, prerelease: Bool = false,
                      assets: [String] = ["Latch.dmg", "Latch.dmg.sha256"], scheme: String = "https",
                      htmlURL: String? = nil, size: Int = 1) -> Data {
        let list = assets.map {
            #"{"name": "\#($0)", "browser_download_url": "\#(scheme)://github.com/laldinsoft/latch/releases/download/\#(tag)/\#($0)", "size": \#(size)}"#
        }.joined(separator: ",")
        let html = htmlURL ?? "https://github.com/laldinsoft/latch/releases/tag/\(tag)"
        return Data("""
        {"tag_name": "\(tag)", "name": "Latch 0.4.0", "draft": \(draft), "prerelease": \(prerelease),
         "html_url": "\(html)", "assets": [\(list)], "body": "notes"}
        """.utf8)
    }

    func testReadsGitHubsLatestRelease() throws {
        let r = try UpdateFeed.parse(feed())
        XCTAssertEqual(r.version, v("0.4.0"))
        XCTAssertEqual(r.tag, "v0.4.0")
        XCTAssertEqual(r.diskImage.absoluteString, "https://github.com/laldinsoft/latch/releases/download/v0.4.0/Latch.dmg")
        XCTAssertEqual(r.checksum.lastPathComponent, "Latch.dmg.sha256")
        XCTAssertEqual(r.diskImageSize, 1)
        XCTAssertEqual(r.page.absoluteString, "https://github.com/laldinsoft/latch/releases/tag/v0.4.0")
        XCTAssertEqual(UpdateFeed.latestURL.absoluteString, "https://api.github.com/repos/laldinsoft/latch/releases/latest")
    }

    /// The feed's html_url is never opened: the page is built from the repository and the tag.
    func testReleasePageNeverComesFromTheFeed() throws {
        for hostile in ["file:///System/Applications/Calculator.app", "x-custom-scheme://run", "//evil.example/x",
                        "https://evil.example/laldinsoft/latch/releases/tag/v0.4.0", "javascript:alert(1)"] {
            let r = try UpdateFeed.parse(feed(htmlURL: hostile))
            XCTAssertEqual(r.page.absoluteString, "https://github.com/laldinsoft/latch/releases/tag/v0.4.0", hostile)
        }
    }

    func testReleasePageNeedsAPlainTag() {
        XCTAssertEqual(UpdateFeed.releasePage(tag: "v1.2.3")?.absoluteString, "https://github.com/laldinsoft/latch/releases/tag/v1.2.3")
        for bad in ["1.2.3", "v1.2.3/../../x", "v1.2.3?x=1", "v1.2.3#x", "v1.2.3%2F", "v", "vv1.2", "v1.2.3-beta"] {
            XCTAssertNil(UpdateFeed.releasePage(tag: bad), bad)
        }
        // A tag without the "v" isn't a release this repo makes: refused as a whole.
        XCTAssertThrowsError(try UpdateFeed.parse(feed(tag: "0.4.0")))
    }

    func testFileAssetsOnlyWhenAllowed() {
        XCTAssertThrowsError(try UpdateFeed.parse(feed(scheme: "file")), "release builds: https only")
        XCTAssertNoThrow(try UpdateFeed.parse(feed(scheme: "file"), allowFileAssets: true), "a local test feed")
    }

    func testOversizedReleasesAreRefusedEarly() {
        XCTAssertThrowsError(try UpdateFeed.parse(feed(size: UpdateLimits.diskImageBytes + 1))) {
            XCTAssertEqual($0 as? UpdateFeed.ParseError, .tooLarge("Latch.dmg"))
        }
        XCTAssertNoThrow(try UpdateFeed.parse(feed(size: UpdateLimits.checksumBytes)))
        var big = feed()
        big.append(Data(repeating: 0x20, count: UpdateLimits.feedBytes))
        XCTAssertThrowsError(try UpdateFeed.parse(big))
    }

    func testRefusesDraftsPrereleasesAndJunk() {
        XCTAssertThrowsError(try UpdateFeed.parse(feed(draft: true)))
        XCTAssertThrowsError(try UpdateFeed.parse(feed(prerelease: true)))
        XCTAssertThrowsError(try UpdateFeed.parse(Data("{}".utf8)))
        XCTAssertThrowsError(try UpdateFeed.parse(Data("<html>rate limited</html>".utf8)))
        XCTAssertThrowsError(try UpdateFeed.parse(feed(tag: "nightly"))) { error in
            XCTAssertEqual(error as? UpdateFeed.ParseError, .badVersion("nightly"))
        }
    }

    func testNeedsBothAssetsOverHTTPS() {
        XCTAssertThrowsError(try UpdateFeed.parse(feed(assets: ["Latch.dmg"]))) { error in
            XCTAssertEqual(error as? UpdateFeed.ParseError, .missingAsset("Latch.dmg.sha256"))
        }
        // Another app's assets are not ours.
        XCTAssertThrowsError(try UpdateFeed.parse(feed(assets: ["TradingClock.dmg", "TradingClock.dmg.sha256"])))
        XCTAssertThrowsError(try UpdateFeed.parse(feed(scheme: "http")))
        XCTAssertThrowsError(try UpdateFeed.parse(feed(scheme: "ftp")))
    }

    func testReadsShasumLines() {
        let hex = "2c4176f858be8e69f9672a45c388505025394fbb5247fd113d778c095df4765f"
        XCTAssertEqual(UpdateFeed.parseChecksum("\(hex)  Latch.dmg\n"), hex)
        XCTAssertEqual(UpdateFeed.parseChecksum(hex.uppercased()), hex)
        XCTAssertNil(UpdateFeed.parseChecksum(""))
        XCTAssertNil(UpdateFeed.parseChecksum("abc  Latch.dmg"))
        XCTAssertNil(UpdateFeed.parseChecksum(String(repeating: "g", count: 64)))
    }

    // MARK: When it may act

    func testNothingHappensUnlessUnlocked() {
        for phase in [LockPhase.locked, .authenticating(attempt: 1), .authenticating(attempt: 7)] {
            XCTAssertFalse(UpdateTiming.mayAct(phase: phase, lockAskedAt: nil, now: 10_000), "\(phase)")
            XCTAssertFalse(UpdateTiming.isQuiet(phase: phase, lockAskedAt: nil, unlockedSince: 0, now: 10_000), "\(phase)")
        }
        XCTAssertTrue(UpdateTiming.mayAct(phase: .unlocked, lockAskedAt: nil, now: 10_000))
        XCTAssertTrue(UpdateTiming.isQuiet(phase: .unlocked, lockAskedAt: nil, unlockedSince: 0, now: 10_000))
    }

    /// A lock asked for from the menu waits for the menu to close and expires 2 s after the click:
    /// until then it may still start.
    func testALockAskedForHoldsEverythingForItsTwoSeconds() {
        XCTAssertEqual(LockTiming.deferredLockLimit, 2)
        XCTAssertFalse(UpdateTiming.mayAct(phase: .unlocked, lockAskedAt: 1000, now: 1000))
        XCTAssertFalse(UpdateTiming.mayAct(phase: .unlocked, lockAskedAt: 1000, now: 1002))
        XCTAssertTrue(UpdateTiming.mayAct(phase: .unlocked, lockAskedAt: 1000, now: 1002.01))
    }

    /// A lock asked for restarts the minute, even one that never started.
    func testAnInstallNobodyIsWaitingOnWaitsAMinuteAfterALockRequest() {
        XCTAssertFalse(UpdateTiming.isQuiet(phase: .unlocked, lockAskedAt: 1000, unlockedSince: 0, now: 1003))
        XCTAssertFalse(UpdateTiming.isQuiet(phase: .unlocked, lockAskedAt: 1000, unlockedSince: 0, now: 1059.9))
        XCTAssertTrue(UpdateTiming.isQuiet(phase: .unlocked, lockAskedAt: 1000, unlockedSince: 0, now: 1060))
        XCTAssertFalse(UpdateTiming.isQuiet(phase: .unlocked, lockAskedAt: 1000, unlockedSince: 1050, now: 1100), "unlocked 50 s ago")
    }

    func testAnInstallNobodyIsWaitingOnWaitsAMinuteAfterUnlocking() {
        XCTAssertFalse(UpdateTiming.isQuiet(phase: .unlocked, lockAskedAt: nil, unlockedSince: 1000, now: 1000))
        XCTAssertFalse(UpdateTiming.isQuiet(phase: .unlocked, lockAskedAt: nil, unlockedSince: 1000, now: 1059.9))
        XCTAssertTrue(UpdateTiming.isQuiet(phase: .unlocked, lockAskedAt: nil, unlockedSince: 1000, now: 1060))
        XCTAssertEqual(UpdateTiming.settle, 60)
    }

    func testDailyCheck() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(UpdateTiming.checkIsDue(last: nil, now: now))
        XCTAssertFalse(UpdateTiming.checkIsDue(last: now.addingTimeInterval(-23 * 3600), now: now))
        XCTAssertTrue(UpdateTiming.checkIsDue(last: now.addingTimeInterval(-24 * 3600), now: now))
        XCTAssertTrue(UpdateTiming.checkIsDue(last: now.addingTimeInterval(3600), now: now), "clock set back")
    }
}
