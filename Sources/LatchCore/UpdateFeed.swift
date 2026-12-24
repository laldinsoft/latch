import Foundation

/// A release version: "0.3.0", "v1.2" (= 1.2.0). Numbers only; anything else (a
/// pre-release suffix, junk) is not a version the updater will act on.
public struct AppVersion: Comparable, CustomStringConvertible, Sendable {
    public let parts: [Int]

    public init?(_ text: String) {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
        let pieces = s.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(pieces.count) else { return nil }
        var parts: [Int] = []
        for p in pieces {
            guard !p.isEmpty, p.allSatisfy(\.isASCII), p.allSatisfy(\.isNumber), let n = Int(p) else { return nil }
            parts.append(n)
        }
        while parts.count < 3 { parts.append(0) }
        self.parts = parts
    }

    public var description: String {
        var p = parts
        while p.count > 3, p.last == 0 { p.removeLast() }
        return p.map(String.init).joined(separator: ".")
    }

    public static func < (a: AppVersion, b: AppVersion) -> Bool {
        for i in 0..<max(a.parts.count, b.parts.count) {
            let x = i < a.parts.count ? a.parts[i] : 0, y = i < b.parts.count ? b.parts[i] : 0
            if x != y { return x < y }
        }
        return false
    }

    public static func == (a: AppVersion, b: AppVersion) -> Bool { !(a < b) && !(b < a) }
}

/// The newest release as GitHub's `releases/latest` describes it.
public struct ReleaseInfo: Equatable, Sendable {
    public let version: AppVersion
    public let tag: String
    public let diskImage: URL
    public let checksum: URL
    /// The image's size as the feed declares it, if it does. Only used to refuse early;
    /// the download itself is capped whatever this says.
    public let diskImageSize: Int?
    /// The release's page on GitHub, built from the repository and the validated tag.
    /// The feed's own `html_url` is never used.
    public let page: URL

    public static let diskImageName = "Latch.dmg"
    public static let checksumName = "Latch.dmg.sha256"
}

/// The most the updater will read of each thing it downloads. Curtain's image, the nearest
/// sibling, is about 1.1 MB; the caps leave plenty of room and stop a broken or hostile server
/// from filling memory or the disk before the signature check could refuse it.
public enum UpdateLimits {
    public static let feedBytes = 1 << 20           // 1 MiB of release JSON
    public static let checksumBytes = 4 << 10       // 4 KiB for one shasum line
    public static let diskImageBytes = 32 << 20     // 32 MiB
}

public enum UpdateFeed {
    /// The repository's latest published release (drafts and pre-releases are excluded
    /// by GitHub). No key: the public API allows 60 requests an hour per address, and
    /// the app asks about once a day.
    public static let latestURL = URL(string: "https://api.github.com/repos/laldinsoft/latch/releases/latest")!
    public static let releasesPage = URL(string: "https://github.com/laldinsoft/latch/releases/latest")!

    public enum ParseError: Error, Equatable, LocalizedError {
        case notARelease, badVersion(String), missingAsset(String), tooLarge(String)
        public var errorDescription: String? {
            switch self {
            case .notARelease: return "The release feed could not be read."
            case .badVersion(let tag): return "The latest release has no plain version number (\(tag))."
            case .missingAsset(let name): return "The latest release has no \(name)."
            case .tooLarge(let name): return "The latest release's \(name) is larger than an update can be."
            }
        }
    }

    private struct Wire: Decodable {
        struct Asset: Decodable { let name: String; let browser_download_url: String; let size: Int? }
        let tag_name: String
        let draft: Bool?
        let prerelease: Bool?
        let assets: [Asset]
    }

    /// Reads GitHub's `releases/latest`. Assets must be `https`; `allowFileAssets` is for
    /// tests and debug builds pointed at a local feed.
    public static func parse(_ data: Data, allowFileAssets: Bool = false) throws -> ReleaseInfo {
        guard data.count <= UpdateLimits.feedBytes,
              let wire = try? JSONDecoder().decode(Wire.self, from: data), wire.draft != true, wire.prerelease != true else {
            throw ParseError.notARelease
        }
        guard let version = AppVersion(wire.tag_name), let page = releasePage(tag: wire.tag_name) else {
            throw ParseError.badVersion(wire.tag_name)
        }
        let schemes = allowFileAssets ? ["https", "file"] : ["https"]
        func asset(_ name: String) throws -> Wire.Asset {
            guard let a = wire.assets.first(where: { $0.name == name }), let url = URL(string: a.browser_download_url),
                  schemes.contains(url.scheme?.lowercased() ?? ""), url.scheme == "file" || url.host?.isEmpty == false else {
                throw ParseError.missingAsset(name)
            }
            return a
        }
        let image = try asset(ReleaseInfo.diskImageName), sum = try asset(ReleaseInfo.checksumName)
        if let size = image.size, size > UpdateLimits.diskImageBytes { throw ParseError.tooLarge(ReleaseInfo.diskImageName) }
        if let size = sum.size, size > UpdateLimits.checksumBytes { throw ParseError.tooLarge(ReleaseInfo.checksumName) }
        return ReleaseInfo(version: version, tag: wire.tag_name,
                           diskImage: URL(string: image.browser_download_url)!,
                           checksum: URL(string: sum.browser_download_url)!,
                           diskImageSize: image.size, page: page)
    }

    /// `https://github.com/laldinsoft/latch/releases/tag/<tag>` for a tag that is
    /// "v" and a plain version ("v0.4.0"); nil for anything else.
    public static func releasePage(tag: String) -> URL? {
        guard tag.hasPrefix("v"), AppVersion(tag) != nil,
              tag.allSatisfy({ $0 == "v" || $0 == "." || ($0.isASCII && $0.isNumber) }) else { return nil }
        return URL(string: "https://github.com/laldinsoft/latch/releases/tag/\(tag)")
    }

    /// The hex digest from a `shasum -a 256` line ("<64 hex>  Latch.dmg"), lower-cased.
    public static func parseChecksum(_ text: String) -> String? {
        guard let first = text.split(whereSeparator: \.isWhitespace).first else { return nil }
        let hex = first.lowercased()
        guard hex.count == 64, hex.allSatisfy({ $0.isHexDigit && $0.isASCII }) else { return nil }
        return hex
    }
}

/// When the updater may show a window, install or relaunch.
///
/// A relaunch quits the app, and a quitting Latch lets go of the input: an update while locked
/// would be an unlock without authentication. So nothing about an update happens unless Latch is
/// unlocked, with no prompt up and no lock asked for.
public enum UpdateTiming {
    /// How long Latch must have been unlocked before an install the user isn't waiting on (an
    /// automatic one, or a click held over a lock) relaunches it. Someone who has just unlocked may
    /// be about to lock again.
    public static let settle: TimeInterval = 60

    /// A window, or an install the user has just asked for: only while unlocked and no lock has been
    /// asked for within `LockTiming.deferredLockLimit`. (A lock asked for inside an alert or menu
    /// waits at most that long from the press, then either starts or is dropped.) Times are seconds
    /// of the monotonic clock.
    public static func mayAct(phase: LockPhase, lockAskedAt: TimeInterval?, now: TimeInterval) -> Bool {
        phase == .unlocked && (lockAskedAt.map { now - $0 > LockTiming.deferredLockLimit } ?? true)
    }

    /// An automatic or held install: `mayAct`, and unlocked for at least `settle` seconds with no
    /// lock asked for meanwhile (one that never started, because it expired, counts too).
    public static func isQuiet(phase: LockPhase, lockAskedAt: TimeInterval?, unlockedSince: TimeInterval, now: TimeInterval,
                               settle: TimeInterval = settle) -> Bool {
        let since = max(unlockedSince, lockAskedAt ?? unlockedSince)
        return mayAct(phase: phase, lockAskedAt: lockAskedAt, now: now) && now - since >= settle
    }

    /// Whether a check is due: none yet, or the last was at least `interval` ago (or in
    /// the future, after a clock change).
    public static func checkIsDue(last: Date?, now: Date, interval: TimeInterval = 24 * 3600) -> Bool {
        guard let last else { return true }
        let elapsed = now.timeIntervalSince(last)
        return elapsed >= interval || elapsed < 0
    }
}
