import CryptoKit
import LatchCore
import Foundation
import Security

/// Downloads a release, proves it is ours, and swaps it in for the running copy, in
/// two steps:
/// - `prepare` downloads, checks and stages the new app beside nothing the user has.
///   It can take as long as it likes, and leaves the installed app untouched.
/// - `commit` re-checks the staged app and exchanges it with the installed one in a
///   single atomic rename. If the volume can't do that, it refuses and changes nothing.
///
/// What must hold before anything is installed:
/// - the disk image matches the published SHA-256 and is signed by our team;
/// - the app inside is signed with Laldinsoft's Developer ID (team A8F2K75G7M), carries
///   a notarization ticket, has this bundle id, and is sealed intact (every file);
/// - Gatekeeper accepts it (`spctl --assess`);
/// - its version is the one the release announced, and newer than the running one.
///
/// The same bundle id and the same Developer ID team make up the released app's designated
/// requirement, which is what macOS records for Accessibility access, so one release replacing
/// another is expected to keep it (not tested live). A source build is signed ad hoc, with a
/// different designated requirement, and will probably need access granted again.
struct UpdateInstaller: Sendable {
    static let teamID = "A8F2K75G7M"
    static let bundleID = "com.laldinsoft.latch"
    static let appName = "Latch.app"

    /// The code requirement every installed build must meet.
    static func appRequirement(team: String = teamID, bundleID: String = bundleID) -> String {
        // Developer ID: an Apple-anchored chain whose intermediate is the Developer ID CA
        // (…6.2.6) and whose leaf is a Developer ID Application certificate (…6.1.13).
        "identifier \"\(bundleID)\" and anchor apple generic"
            + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
            + " and certificate leaf[subject.OU] = \"\(team)\""
            + " and notarized"
    }

    static func diskImageRequirement(team: String = teamID) -> String {
        "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
    }

    enum Failure: LocalizedError, Equatable {
        case notAnAppBundle(String)
        case translocated
        case notWritable(String)
        case download(String)
        case tooLarge(String)
        case badChecksumFile
        case checksumMismatch
        case untrustedDiskImage(String)
        case mountFailed(String)
        case noAppInDiskImage
        case untrustedApp(String)
        case gatekeeperRejected(String)
        case wrongBundle(String)
        case versionMismatch(expected: String, found: String)
        case notNewer(String)
        case swapUnsupported(String)
        case replaceFailed(String)
        case notTheRunningCopy
        case targetChanged(String)
        case newerInPlace(String)

        var errorDescription: String? {
            switch self {
            case .notAnAppBundle(let p): return "This copy isn't an app bundle (\(p)), so it can't update itself."
            case .translocated:
                return "macOS is running Latch from a temporary read-only copy. Move it to Applications (or any folder), open it from there, and check again."
            case .notWritable(let folder): return "Latch can't replace itself in \(folder): you don't have permission to change that folder."
            case .download(let why): return "The download failed: \(why)"
            case .tooLarge(let what): return "The download was larger than an update can be (\(what)), so it was stopped."
            case .badChecksumFile: return "The release's checksum file couldn't be read."
            case .checksumMismatch: return "The download doesn't match the release's checksum, so it wasn't installed."
            case .untrustedDiskImage(let why): return "The disk image isn't signed by Laldinsoft, so it wasn't opened (\(why))."
            case .mountFailed(let why): return "The disk image couldn't be opened: \(why)"
            case .noAppInDiskImage: return "The disk image has no Latch app in it."
            case .untrustedApp(let why): return "The new version isn't signed by Laldinsoft and notarized by Apple, so it wasn't installed (\(why))."
            case .gatekeeperRejected(let why): return "Gatekeeper rejected the new version, so it wasn't installed (\(why))."
            case .wrongBundle(let id): return "The disk image holds a different app (\(id)), so it wasn't installed."
            case .versionMismatch(let e, let f): return "The release says \(e) but the app inside is \(f), so it wasn't installed."
            case .notNewer(let v): return "The release (\(v)) isn't newer than this copy."
            case .swapUnsupported(let folder):
                return "The disk holding \(folder) can't swap apps in one step, so Latch left this copy as it was. Download the new version from GitHub and replace the app by hand."
            case .replaceFailed(let why): return "The new version couldn't be put in place, so this copy was left as it was: \(why)"
            case .notTheRunningCopy:
                return "The Latch app on disk isn't the one that is running, so it wasn't updated. Quit Latch and open it again, or download the new version from GitHub and replace the app by hand."
            case .targetChanged(let p):
                return "The Latch app at \(p) was moved or replaced after Latch started, so it was left as it is. Quit Latch and open it again, or download the new version from GitHub and replace the app by hand."
            case .newerInPlace(let v):
                return "Latch \(v) is already in place, so nothing was installed. Quit Latch and open it again to use it."
            }
        }
    }

    /// The copy an update replaces: the bundle this process was started from, as it was at
    /// launch. A cheap check, not a fingerprint: nothing is ever deleted on the strength of
    /// it (whatever comes out of the exchange goes to the Trash), so it only has to catch a
    /// copy that was moved, replaced or updated by hand since launch.
    struct Target: Sendable, Equatable {
        let url: URL
        /// Volume and inode of the bundle directory.
        let device: UInt64
        let inode: UInt64
        /// The version this process is running.
        let version: AppVersion

        /// The bundle at `url`, if it is a directory with our bundle id and `version`.
        static func capture(_ url: URL, version: AppVersion?) -> Target? {
            guard let version, let found = Found.at(url), found.bundleID == UpdateInstaller.bundleID,
                  found.version == version else { return nil }
            return Target(url: url, device: found.device, inode: found.inode, version: version)
        }

        /// The running app's own bundle.
        static func running(_ bundle: Bundle = .main) -> Target? {
            capture(bundle.bundleURL, version: AppVersion(bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""))
        }
    }

    /// What is at a path now: a stat and the Info.plist, nothing more.
    struct Found {
        let device: UInt64
        let inode: UInt64
        let bundleID: String?
        let version: AppVersion?

        static func at(_ url: URL) -> Found? {
            var st = stat()
            guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
            let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")) as? [String: Any]
            return Found(device: UInt64(bitPattern: Int64(st.st_dev)), inode: UInt64(st.st_ino),
                         bundleID: info?["CFBundleIdentifier"] as? String,
                         version: (info?["CFBundleShortVersionString"] as? String).flatMap(AppVersion.init))
        }
    }

    /// A verified new version waiting beside the installed app.
    struct Staged: Sendable, Equatable {
        let version: AppVersion
        /// The verified app, on the installed app's own volume.
        let app: URL
        /// The private folder holding it, made by `prepare`.
        let folder: URL
        /// The copy it replaces.
        let target: Target
        let current: AppVersion?

        var installed: URL { target.url }
    }

    /// What `discard` did.
    enum Cleanup: Equatable, Sendable {
        /// The staging folder is gone (nothing had been exchanged).
        case removed
        /// What came out of the exchange is in the Trash, at this path if macOS said.
        case trashed(URL?)
        /// Something couldn't be moved or removed and is still at this path.
        case left(URL, String)
    }

    var appRequirement = Self.appRequirement()
    var diskImageRequirement = Self.diskImageRequirement()
    var runsGatekeeper = true
    var userAgent = "Latch"
    /// `file:` asset URLs are for tests and debug builds pointed at a local feed.
    var allowsFileURLs: Bool = {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }()
    /// The atomic exchange; swapped out in tests to stand for a volume without it.
    /// Returns 0 or an errno.
    var exchange: @Sendable (String, String) -> Int32 = { a, b in
        renamex_np(a, b, UInt32(RENAME_SWAP)) == 0 ? 0 : errno
    }
    /// Moves an item to the user's Trash; tests replace it with a folder of their own.
    var trash: @Sendable (URL) throws -> URL? = { url in
        var out: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &out)
        return out as URL?
    }

    // MARK: Steps

    /// The copy at the target's path must still be the one that is running: the same
    /// directory (volume and inode), our bundle id and the version we run. A stat and a plist
    /// read, so it is quick enough to run straight before the exchange.
    static func checkTarget(_ target: Target?) throws {
        guard let target else { throw Failure.notTheRunningCopy }
        guard let now = Found.at(target.url) else { throw Failure.targetChanged(target.url.path) }
        if let v = now.version, v > target.version, now.bundleID == bundleID {
            throw Failure.newerInPlace(v.description)
        }
        guard now.device == target.device, now.inode == target.inode, now.bundleID == bundleID,
              now.version == target.version else { throw Failure.targetChanged(target.url.path) }
        try checkReplaceable(target.url)
    }

    /// Fails early, before any download, when the running copy can't be replaced.
    static func checkReplaceable(_ app: URL) throws {
        guard app.pathExtension == "app" else { throw Failure.notAnAppBundle(app.path) }
        if app.path.contains("/AppTranslocation/") { throw Failure.translocated }
        let folder = app.deletingLastPathComponent()
        // Swapping a bundle renames entries in its folder, and the bundle's own ".." entry.
        guard access(folder.path, W_OK) == 0, access(app.path, W_OK) == 0 else {
            throw Failure.notWritable(folder.path)
        }
    }

    /// Fetches the latest release's description.
    func fetchRelease(from feed: URL) async throws -> ReleaseInfo {
        let data = try await fetch(feed, limit: UpdateLimits.feedBytes, accept: "application/vnd.github+json")
        return try UpdateFeed.parse(data, allowFileAssets: allowsFileURLs)
    }

    /// Downloads the disk image into `folder` and checks it against the published SHA-256.
    func download(_ release: ReleaseInfo, into folder: URL) async throws -> URL {
        guard let sumText = String(data: try await fetch(release.checksum, limit: UpdateLimits.checksumBytes), encoding: .utf8),
              let expected = UpdateFeed.parseChecksum(sumText) else { throw Failure.badChecksumFile }
        let dmg = folder.appendingPathComponent(ReleaseInfo.diskImageName)
        try await stream(release.diskImage, to: dmg, limit: UpdateLimits.diskImageBytes)
        try Self.verifyChecksum(of: dmg, expected: expected)
        return dmg
    }

    static func verifyChecksum(of file: URL, expected: String) throws {
        guard let handle = try? FileHandle(forReadingFrom: file) else { throw Failure.checksumMismatch }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == expected.lowercased() else { throw Failure.checksumMismatch }
    }

    /// Copies the app out of the disk image into `folder` and returns the copy. The image
    /// is checked before it is mounted and is detached before returning.
    func extractApp(from dmg: URL, into folder: URL) throws -> URL {
        if let why = Self.codeProblem(at: dmg, requirement: diskImageRequirement, nested: false) {
            throw Failure.untrustedDiskImage(why)
        }
        let mount = folder.appendingPathComponent("mount", isDirectory: true)
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        let attach = Self.run("/usr/bin/hdiutil", ["attach", dmg.path, "-nobrowse", "-noautoopen", "-readonly",
                                                    "-mountpoint", mount.path, "-quiet"])
        guard attach.status == 0 else { throw Failure.mountFailed(attach.output) }
        defer {
            _ = Self.run("/usr/bin/hdiutil", ["detach", mount.path, "-force", "-quiet"])
            try? FileManager.default.removeItem(at: mount)
        }
        let source = mount.appendingPathComponent(Self.appName)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: source.path, isDirectory: &isDir), isDir.boolValue else {
            throw Failure.noAppInDiskImage
        }
        let copy = folder.appendingPathComponent(Self.appName)
        try? FileManager.default.removeItem(at: copy)
        let ditto = Self.run("/usr/bin/ditto", [source.path, copy.path])
        guard ditto.status == 0 else { throw Failure.mountFailed("copying the app failed: \(ditto.output)") }
        return copy
    }

    /// Checks the signature, notarization, Gatekeeper's verdict, bundle id and version.
    func verify(app: URL, announced: AppVersion, current: AppVersion?) throws {
        if let why = Self.codeProblem(at: app, requirement: appRequirement, nested: true) {
            throw Failure.untrustedApp(why)
        }
        if runsGatekeeper {
            let spctl = Self.run("/usr/sbin/spctl", ["--assess", "--type", "execute", app.path])
            guard spctl.status == 0 else { throw Failure.gatekeeperRejected(spctl.output) }
        }
        let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any] ?? [:]
        let id = info["CFBundleIdentifier"] as? String ?? "none"
        guard id == Self.bundleID else { throw Failure.wrongBundle(id) }
        let text = info["CFBundleShortVersionString"] as? String ?? "none"
        guard let found = AppVersion(text), found == announced else {
            throw Failure.versionMismatch(expected: announced.description, found: text)
        }
        if let current, !(found > current) { throw Failure.notNewer(found.description) }
    }

    /// Download, check and stage. The installed app is not touched. On failure nothing is
    /// left behind; on success the caller must `commit` or `discard` the result.
    func prepare(_ release: ReleaseInfo, over target: Target, current: AppVersion?) async throws -> Staged {
        if let current, !(release.version > current) { throw Failure.notNewer(release.version.description) }
        try Self.checkTarget(target)
        let installed = target.url
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("\(Self.workPrefix)\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        let dmg = try await download(release, into: work)
        // Stage on the installed copy's own volume, so the exchange is a rename.
        let folder: URL
        do {
            folder = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: installed, create: true)
        } catch {
            throw Failure.notWritable(installed.deletingLastPathComponent().path)
        }
        do {
            let app = try extractApp(from: dmg, into: folder)
            try verify(app: app, announced: release.version, current: current)
            return Staged(version: release.version, app: app, folder: folder, target: target, current: current)
        } catch {
            try? fm.removeItem(at: folder)
            throw error
        }
    }

    /// Checks the staged app again: time has passed since `prepare`. This can take a
    /// second or more (`spctl` runs), so it comes *before* the final go-ahead, and
    /// `swap` after it does nothing but the exchange. Returns the staged folder's volume and
    /// inode, the same before and after the check, so `swap` can refuse any other folder.
    func reverify(_ staged: Staged) throws -> Verified {
        guard let before = Verified.of(staged.app) else { throw Failure.untrustedApp("the staged copy is missing") }
        try verify(app: staged.app, announced: staged.version, current: staged.current)
        guard Verified.of(staged.app) == before else { throw Failure.untrustedApp("the staged copy changed") }
        return before
    }

    /// The staged folder as verified: its volume and inode.
    struct Verified: Sendable, Equatable {
        let device: UInt64
        let inode: UInt64

        /// Nil unless `url` is a directory (not a link).
        static func of(_ url: URL) -> Verified? {
            Found.at(url).map { Verified(device: $0.device, inode: $0.inode) }
        }
    }

    /// Re-verify, then swap, with no gate in between (tests and tools; the app goes through
    /// `Updater.commitIfAllowed`, which checks the lock between the two).
    func commit(_ staged: Staged) throws {
        try swap(staged, verified: try reverify(staged))
    }

    /// Exchanges the staged app with the installed one in a single rename. Quick: the staged
    /// folder must still be the one `reverify` checked (a stat), the target passes the cheap
    /// check (a stat and a plist read), then one system call. Anything else is refused untouched.
    func swap(_ staged: Staged, verified: Verified) throws {
        guard Verified.of(staged.app) == verified else { throw Failure.untrustedApp("the staged copy changed") }
        try Self.checkTarget(staged.target)
        let status = exchange(staged.app.path, staged.installed.path)
        guard status == 0 else {
            // A failed exchange moved nothing: the installed app is where it was.
            if status == ENOTSUP || status == EINVAL {
                throw Failure.swapUnsupported(staged.installed.deletingLastPathComponent().path)
            }
            throw Failure.replaceFailed(String(cString: strerror(status)))
        }
    }

    /// Cleans up after an update:
    /// - after a successful exchange, whatever came out of it (normally the old copy) goes to
    ///   the Trash, never deleted, then the emptied staging folder is removed. If the Trash
    ///   refuses, it stays where it is and `.left` says where;
    /// - otherwise nothing was exchanged: the staging folder is ours (`prepare` made it in
    ///   the system's item-replacement directory) and is removed whole. A failure is `.left`.
    @discardableResult
    func discard(_ staged: Staged, committed: Bool) -> Cleanup {
        let fm = FileManager.default
        guard committed else {
            do { try fm.removeItem(at: staged.folder); return .removed } catch {
                NSLog("Latch: couldn't remove the update's staging folder %@: %@", staged.folder.path, error.localizedDescription)
                return .left(staged.folder, error.localizedDescription)
            }
        }
        var outcome = Cleanup.removed
        var st = stat()
        if lstat(staged.app.path, &st) == 0 {
            do { outcome = .trashed(try trash(staged.app)) } catch {
                NSLog("Latch: the previous copy is still at %@: %@", staged.app.path, error.localizedDescription)
                return .left(staged.app, error.localizedDescription)
            }
        } else if errno != ENOENT {
            // Can't tell whether it is there: keep the path rather than call it clean.
            let why = String(cString: strerror(errno))
            NSLog("Latch: the previous copy may still be at %@: %@", staged.app.path, why)
            return .left(staged.app, why)
        }
        rmdir(staged.folder.path)  // only if empty
        return outcome
    }

    /// The prefix of the download folders `prepare` makes in the temporary directory.
    ///
    /// There is deliberately no sweep of leftovers at launch. A crash or forced quit during
    /// an update can leave a download folder (here) or a staging folder (the system's
    /// item-replacement directory); both are in the user's temporary folders, which macOS
    /// clears on its own. A stored path or a name prefix is never enough proof that a folder
    /// is safe to delete (Trading Clock QA, 2 Dec 2026).
    static let workPrefix = "LatchUpdate-"

    // MARK: Transfers

    /// The feed and checksum: at most `limit` bytes, or the transfer stops.
    private func fetch(_ url: URL, limit: Int, accept: String? = nil) async throws -> Data {
        var out = Data()
        try await receive(url, limit: limit, accept: accept) { out.append($0) }
        return out
    }

    /// The image, written to `file` as it arrives, at most `limit` bytes.
    private func stream(_ url: URL, to file: URL, limit: Int) async throws {
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        do {
            try await receive(url, limit: limit, accept: nil) { try handle.write(contentsOf: $0) }
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    /// Reads `url` in chunks, refusing a declared length over `limit` before reading and
    /// stopping as soon as more than `limit` bytes arrive, whatever was declared. Only
    /// `https` (and `file` where allowed) is followed, redirects included.
    private func receive(_ url: URL, limit: Int, accept: String?, chunk: (Data) throws -> Void) async throws {
        guard Self.allowed(url, files: allowsFileURLs) else { throw Failure.download("refused \(url.scheme ?? "?") address") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let accept { request.setValue(accept, forHTTPHeaderField: "Accept") }
        let name = url.lastPathComponent
        do {
            let (bytes, response) = try await Self.session.bytes(for: request, delegate: RedirectPolicy())
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                throw Failure.download("\(name): HTTP \(http.statusCode)")
            }
            if response.expectedContentLength > Int64(limit) { throw Failure.tooLarge(name) }
            var buffer = Data()
            buffer.reserveCapacity(64 << 10)
            var total = 0
            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count == 64 << 10 {
                    total += buffer.count
                    if total > limit { throw Failure.tooLarge(name) }
                    try chunk(buffer)
                    buffer.removeAll(keepingCapacity: true)
                }
            }
            total += buffer.count
            if total > limit { throw Failure.tooLarge(name) }
            if !buffer.isEmpty { try chunk(buffer) }
        } catch let f as Failure {
            throw f
        } catch {
            throw Failure.download(error.localizedDescription)
        }
    }

    static func allowed(_ url: URL, files: Bool) -> Bool {
        switch url.scheme?.lowercased() {
        case "https": return url.host?.isEmpty == false
        case "file": return files
        default: return false
        }
    }

    /// No cookies, no cache, and a ceiling on the whole transfer.
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 30
        c.timeoutIntervalForResource = 300
        c.httpShouldSetCookies = false
        c.urlCache = nil
        return URLSession(configuration: c)
    }()

    /// GitHub's asset links redirect to its download host; any redirect must stay `https`.
    private final class RedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            guard let url = request.url, UpdateInstaller.allowed(url, files: false) else { return nil }
            return request
        }
    }

    // MARK: Helpers

    /// Nil when the code at `url` is validly signed and meets `requirement`; otherwise why not.
    static func codeProblem(at url: URL, requirement: String, nested: Bool) -> String? {
        var code: SecStaticCode?
        var status = SecStaticCodeCreateWithPath(url as CFURL, [], &code)
        guard status == errSecSuccess, let code else { return message(status) }
        var req: SecRequirement?
        status = SecRequirementCreateWithString(requirement as CFString, [], &req)
        guard status == errSecSuccess, let req else { return "bad requirement: \(message(status))" }
        var flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures)
        if nested { flags.insert(SecCSFlags(rawValue: kSecCSCheckNestedCode)) }
        status = SecStaticCodeCheckValidity(code, flags, req)
        return status == errSecSuccess ? nil : message(status)
    }

    private static func message(_ status: OSStatus) -> String {
        (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
    }

    struct Output { let status: Int32; let output: String }

    static func run(_ tool: String, _ args: [String]) -> Output {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return Output(status: -1, output: error.localizedDescription) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return Output(status: p.terminationStatus, output: text)
    }
}
