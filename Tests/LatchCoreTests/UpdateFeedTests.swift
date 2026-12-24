import Foundation
import XCTest
@testable import LatchCore

/// Ported from Trading Clock's UpdateFeedTests with Latch's names; the market-hours timing tests
/// are gone with the market hours.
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

    private func feed(tag: String = "v0.2.0", draft: Bool = false, prerelease: Bool = false,
                      assets: [String] = ["Latch.dmg", "Latch.dmg.sha256"], scheme: String = "https",
                      htmlURL: String? = nil, size: Int = 1) -> Data {
        let list = assets.map {
            #"{"name": "\#($0)", "browser_download_url": "\#(scheme)://github.com/laldinsoft/latch/releases/download/\#(tag)/\#($0)", "size": \#(size)}"#
        }.joined(separator: ",")
        let html = htmlURL ?? "https://github.com/laldinsoft/latch/releases/tag/\(tag)"
        return Data("""
        {"tag_name": "\(tag)", "name": "Latch 0.2.0", "draft": \(draft), "prerelease": \(prerelease),
         "html_url": "\(html)", "assets": [\(list)], "body": "notes"}
        """.utf8)
    }

    func testReadsGitHubsLatestRelease() throws {
        let r = try UpdateFeed.parse(feed())
        XCTAssertEqual(r.version, v("0.2.0"))
        XCTAssertEqual(r.tag, "v0.2.0")
        XCTAssertEqual(r.diskImage.absoluteString, "https://github.com/laldinsoft/latch/releases/download/v0.2.0/Latch.dmg")
        XCTAssertEqual(r.checksum.lastPathComponent, "Latch.dmg.sha256")
        XCTAssertEqual(r.diskImageSize, 1)
        XCTAssertEqual(r.page.absoluteString, "https://github.com/laldinsoft/latch/releases/tag/v0.2.0")
        XCTAssertEqual(UpdateFeed.latestURL.absoluteString, "https://api.github.com/repos/laldinsoft/latch/releases/latest")
    }

    func testReleasePageNeverComesFromTheFeed() throws {
        for hostile in ["file:///System/Applications/Calculator.app", "x-custom-scheme://run", "//evil.example/x",
                        "https://evil.example/laldinsoft/latch/releases/tag/v0.2.0", "javascript:alert(1)"] {
            let r = try UpdateFeed.parse(feed(htmlURL: hostile))
            XCTAssertEqual(r.page.absoluteString, "https://github.com/laldinsoft/latch/releases/tag/v0.2.0", hostile)
        }
    }

    func testReleasePageNeedsAPlainTag() {
        XCTAssertEqual(UpdateFeed.releasePage(tag: "v1.2.3")?.absoluteString, "https://github.com/laldinsoft/latch/releases/tag/v1.2.3")
        for bad in ["1.2.3", "v1.2.3/../../x", "v1.2.3?x=1", "v1.2.3#x", "v1.2.3%2F", "v", "vv1.2", "v1.2.3-beta"] {
            XCTAssertNil(UpdateFeed.releasePage(tag: bad), bad)
        }
        XCTAssertThrowsError(try UpdateFeed.parse(feed(tag: "0.2.0")))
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
        XCTAssertThrowsError(try UpdateFeed.parse(feed(assets: ["TradingClock.dmg", "TradingClock.dmg.sha256"])),
                             "another app's assets")
        XCTAssertThrowsError(try UpdateFeed.parse(feed(scheme: "http")))
        XCTAssertThrowsError(try UpdateFeed.parse(feed(scheme: "ftp")))
    }

    func testReadsShasumLines() {
        let hex = "b55e67781db50052d250d33ecedd51ace8d951ae9f1307457e93ef9deedb5cb5"
        XCTAssertEqual(UpdateFeed.parseChecksum("\(hex)  Latch.dmg\n"), hex)
        XCTAssertEqual(UpdateFeed.parseChecksum(hex.uppercased()), hex)
        XCTAssertNil(UpdateFeed.parseChecksum(""))
        XCTAssertNil(UpdateFeed.parseChecksum("abc  Latch.dmg"))
        XCTAssertNil(UpdateFeed.parseChecksum(String(repeating: "g", count: 64)))
    }

    // MARK: Timing

    func testDailyCheck() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(UpdateTiming.checkIsDue(last: nil, now: now))
        XCTAssertFalse(UpdateTiming.checkIsDue(last: now.addingTimeInterval(-23 * 3600), now: now))
        XCTAssertTrue(UpdateTiming.checkIsDue(last: now.addingTimeInterval(-24 * 3600), now: now))
        XCTAssertTrue(UpdateTiming.checkIsDue(last: now.addingTimeInterval(3600), now: now), "clock set back")
    }
}
