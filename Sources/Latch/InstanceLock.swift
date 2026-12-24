import Foundation

/// One Latch at a time (QA D1). An exclusive `flock` on a file in the user's temporary folder: the
/// first copy holds it, a second copy fails to take it and quits before doing anything. The kernel
/// drops the lock when the holder exits or crashes, so a stale file never blocks the next launch.
final class InstanceLock {
    private var descriptor: Int32 = -1

    static let defaultPath = FileManager.default.temporaryDirectory.appendingPathComponent("com.laldinsoft.latch.lock").path

    /// True if this process now holds the lock.
    func acquire(path: String = InstanceLock.defaultPath) -> Bool {
        guard descriptor < 0 else { return true }
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return false
        }
        descriptor = fd
        return true
    }

    func release() {
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }

    deinit { release() }
}
