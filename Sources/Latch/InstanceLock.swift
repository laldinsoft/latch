import AppKit

/// One Latch at a time. An exclusive `flock` on a file in the user's own Application Support folder
/// (stable, private, not cleaned like the temporary folder): the first copy holds it for its whole
/// life, and a second copy that finds it held quits before doing anything. The kernel drops the lock
/// when the holder exits or crashes, so a stale file never blocks the next launch.
///
/// A file that is replaced while held, or can't be opened, defeats the lock (QA, round 3), so the
/// running apps are checked as well: `olderCopyRunning`.
final class InstanceLock {
    enum Result: Equatable {
        case acquired
        /// Another process holds it.
        case heldElsewhere
        /// The file couldn't be opened or locked for another reason (errno).
        case failed(Int32)
    }

    private var descriptor: Int32 = -1

    static var defaultPath: String {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("com.laldinsoft.latch").appendingPathComponent("instance.lock").path
    }

    func acquire(path: String = InstanceLock.defaultPath) -> Result {
        guard descriptor < 0 else { return .acquired }
        let folder = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return .failed(errno) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let error = errno
            close(fd)
            return error == EWOULDBLOCK ? .heldElsewhere : .failed(error)
        }
        descriptor = fd
        return .acquired
    }

    func release() {
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }

    deinit { release() }

    /// Another running copy of this app that started before this one (on a tie, the lower process ID
    /// counts as first), so that of two copies starting together exactly one stays.
    static func olderCopyRunning(bundleID: String? = Bundle.main.bundleIdentifier) -> Bool {
        guard let bundleID else { return false }
        let me = NSRunningApplication.current
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).contains {
            !$0.isTerminated && $0.processIdentifier != me.processIdentifier
                && startedFirst(($0.launchDate, $0.processIdentifier), than: (me.launchDate, me.processIdentifier))
        }
    }

    static func startedFirst(_ a: (Date?, pid_t), than b: (Date?, pid_t)) -> Bool {
        if let da = a.0, let db = b.0, da != db { return da < db }
        return a.1 < b.1
    }
}
