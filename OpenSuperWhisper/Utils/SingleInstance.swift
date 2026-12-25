import AppKit

/// Keeps one WorkFlow running per user. The first holds a lock on a file for
/// as long as it runs, however it ends. A later one asks the first to come
/// forward and quits.
@MainActor
final class SingleInstance {
    static let shared = SingleInstance(lockFile: FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask
    ).first!.appendingPathComponent(Bundle.main.bundleIdentifier!).appendingPathComponent("running.lock"))

    private let lockFile: URL
    private let request: Notification.Name
    private var descriptor: Int32 = -1
    private var observer: NSObjectProtocol?

    init(lockFile: URL) {
        self.lockFile = lockFile
        request = Notification.Name("\(lockFile.path).show")
    }

    /// Whether this is the WorkFlow that runs. When another one is, returns
    /// false once it has come forward, or after `patience` without an answer:
    /// one that is quitting does not answer, takes up to 3 seconds to go, and
    /// then leaves the lock to this one.
    func claim(patience: TimeInterval = 5) -> Bool {
        try? FileManager.default.createDirectory(at: lockFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Close-on-exec: a helper process must not keep the lock after WorkFlow quits.
        descriptor = open(lockFile.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        // A Mac that cannot make the file still gets its WorkFlow.
        guard descriptor >= 0 else { return true }
        guard flock(descriptor, LOCK_EX | LOCK_NB) != 0 else { return true }
        guard errno == EWOULDBLOCK else { return true }

        let asked = answeredAt()
        DistributedNotificationCenter.default().postNotificationName(request, object: nil, deliverImmediately: true)
        let deadline = Date().addingTimeInterval(patience)
        while Date() < deadline {
            usleep(50_000)
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return true }
            if answeredAt() != asked { break }
        }
        close(descriptor)
        descriptor = -1
        return false
    }

    /// Runs `show` whenever a later WorkFlow asks, then answers it by
    /// touching the lock file.
    func onSecondLaunch(_ show: @escaping @MainActor () -> Void) {
        observer = DistributedNotificationCenter.default().addObserver(forName: request, object: nil, queue: .main) { [descriptor] _ in
            MainActor.assumeIsolated { show() }
            futimes(descriptor, nil)
        }
    }

    private func answeredAt() -> TimeInterval {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return 0 }
        return TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
    }
}
