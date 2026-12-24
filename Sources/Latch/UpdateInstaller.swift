import CryptoKit
import Foundation
import Security
import LatchCore

/// Copied from Trading Clock (`origin/main` a3ba4e9) with Latch's names; the logic is unchanged.
///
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
            }
        }
    }

    /// A verified new version waiting beside the installed app.
    struct Staged: Sendable, Equatable {
        let version: AppVersion
        /// The verified app, on the installed app's own volume.
        let app: URL
        /// The folder holding it, removed by `discard`.
        let folder: URL
        let installed: URL
        let current: AppVersion?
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

    // MARK: Steps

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
    func prepare(_ release: ReleaseInfo, over installed: URL, current: AppVersion?) async throws -> Staged {
        if let current, !(release.version > current) { throw Failure.notNewer(release.version.description) }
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
            return Staged(version: release.version, app: app, folder: folder, installed: installed, current: current)
        } catch {
            try? fm.removeItem(at: folder)
            throw error
        }
    }

    /// Checks the staged app again: time has passed since `prepare`. This can take a
    /// second or more (`spctl` runs), so it comes *before* the final go-ahead, and
    /// `swap` after it does nothing but the exchange.
    func reverify(_ staged: Staged) throws {
        try verify(app: staged.app, announced: staged.version, current: staged.current)
    }

    /// Re-verify, then swap: a manual install, which has no quiet-time gate in between.
    func commit(_ staged: Staged) throws {
        try reverify(staged)
        try swap(staged)
    }

    /// Exchanges the staged app with the installed one in a single rename. Quick: one
    /// `access` check and one system call.
    func swap(_ staged: Staged) throws {
        try Self.checkReplaceable(staged.installed)
        let status = exchange(staged.app.path, staged.installed.path)
        guard status == 0 else {
            // A failed exchange moved nothing: the installed app is where it was.
            if status == ENOTSUP || status == EINVAL {
                throw Failure.swapUnsupported(staged.installed.deletingLastPathComponent().path)
            }
            throw Failure.replaceFailed(String(cString: strerror(status)))
        }
    }

    /// Removes the staging folder. After a successful commit it holds the old copy; it is
    /// only removed once the new app is confirmed in place, so nothing that could be the
    /// only copy is ever deleted.
    static func discard(_ staged: Staged, committed: Bool) {
        if committed {
            let info = NSDictionary(contentsOf: staged.installed.appendingPathComponent("Contents/Info.plist")) as? [String: Any]
            guard (info?["CFBundleShortVersionString"] as? String).flatMap(AppVersion.init) == staged.version else { return }
        }
        try? FileManager.default.removeItem(at: staged.folder)
    }

    /// The prefix of the download folders `prepare` makes in the temporary directory.
    ///
    /// There is deliberately no sweep of leftovers at launch. A crash or forced quit during
    /// an update can leave a download folder (here) or a staging folder (the system's
    /// item-replacement directory); both are in the user's temporary folders, which macOS
    /// clears on its own. A launch-time sweep was tried in Trading Clock and removed (its QA
    /// round 3, P1): a stored path or a name prefix is never enough proof that a folder is safe
    /// to delete.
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
            let (bytes, response) = try await Self.session.bytes(for: request, delegate: RedirectPolicy(files: allowsFileURLs))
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
        let files: Bool
        init(files: Bool) { self.files = files }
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
